#!/bin/zsh

release_automation_fail() {
    print -u2 "release automation: $1"
    return 1
}

release_automation_brew_tool() {
    local explicit_tool="${1:-}"
    local path_tool=""
    local candidate

    if [[ -n "$explicit_tool" ]]; then
        [[ -x "$explicit_tool" ]] || return 1
        print -r -- "$explicit_tool"
        return 0
    fi
    path_tool="$(command -v brew 2>/dev/null || true)"
    for candidate in "$path_tool" /opt/homebrew/bin/brew /usr/local/bin/brew; do
        [[ -n "$candidate" && -x "$candidate" ]] || continue
        print -r -- "$candidate"
        return 0
    done
    return 1
}

release_automation_tap_name() {
    local tap_repo="$1"
    local owner="${tap_repo%%/*}"
    local repository="${tap_repo#*/}"

    [[ "$owner" != "$tap_repo" && -n "$owner" && "$repository" == homebrew-* &&
       "$repository" != */* && -n "${repository#homebrew-}" ]] || return 1
    print -r -- "$owner/${repository#homebrew-}"
}

release_automation_working_tap_name() {
    local suffix="${1:-}"

    if [[ -z "$suffix" ]]; then
        suffix="$(/usr/bin/uuidgen | /usr/bin/tr '[:upper:]' '[:lower:]' | /usr/bin/tr -d '-')"
    fi
    [[ "$suffix" =~ '^[a-z0-9]+$' ]] || return 1
    print -r -- "snip-snap-release/$suffix"
}

release_automation_tap_checkout() {
    local brew_tool="$1"
    local working_tap_name="$2"
    local tap_repo="$3"
    local tap_checkout
    local tap_status

    release_automation_tap_name "$tap_repo" >/dev/null || return 1
    "$brew_tool" tap "$working_tap_name" "https://github.com/$tap_repo.git" >&2 || return 1
    tap_checkout="$("$brew_tool" --repository "$working_tap_name")" || return 1
    [[ -d "$tap_checkout/.git" ]] || return 1
    git -C "$tap_checkout" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1
    tap_status="$(git -C "$tap_checkout" status --porcelain)" || return 1
    [[ -z "$tap_status" ]] || return 1
    print -r -- "$tap_checkout"
}

# Homebrew no longer loads a cask from a path: it reads `--cask PATH` as a bare
# name and looks it up in homebrew/cask. Name the cask inside the working tap.
release_automation_style_cask() {
    local brew_tool="$1"
    local working_tap_name="$2"
    local cask_path="$3"

    "$brew_tool" style --cask "$working_tap_name/${cask_path:t:r}"
}

release_automation_remove_working_tap() {
    local brew_tool="$1"
    local working_tap_name="$2"

    "$brew_tool" untap --force "$working_tap_name" >/dev/null 2>&1
}

# Pushes a checkout's publish commit to main. A merge can land while a release publishes, so a
# rejected push fetches main and replays the commit on it, at most three pushes in all. It stops
# instead when main's published paths no longer match what this commit was built on, so a change
# someone else made to them is never overwritten. The replay must keep the commit's exact changes.
release_automation_push_publish_commit() {
    local checkout="$1"
    shift
    local publish
    local base
    local attempt

    publish="$(git -C "$checkout" rev-parse HEAD)" || return 1
    base="$(git -C "$checkout" rev-parse HEAD~1)" || return 1
    for attempt in 1 2 3; do
        git -C "$checkout" push --quiet origin HEAD:main && return 0
        git -C "$checkout" fetch --quiet origin main || {
            release_automation_fail "could not read main to confirm whether the publish commit reached it"
            return 1
        }
        # A push the remote accepted can still report an error, such as a dropped connection.
        git -C "$checkout" merge-base --is-ancestor HEAD FETCH_HEAD && return 0
        (( attempt < 3 )) || break
        git -C "$checkout" diff --quiet "$base" FETCH_HEAD -- "$@" || {
            release_automation_fail "main changed ${(j:, :)@} while this release was publishing"
            return 1
        }
        # Without --reapply-cherry-picks, an equal change that main later reverted drops the commit.
        git -C "$checkout" rebase --quiet --reapply-cherry-picks FETCH_HEAD || return 1
        git -C "$checkout" diff --quiet "$publish" HEAD -- "$@" || {
            release_automation_fail "replaying the publish commit on main changed ${(j:, :)@}"
            return 1
        }
        base="$(git -C "$checkout" rev-parse FETCH_HEAD)" || return 1
    done
    release_automation_fail "could not push the publish commit to main after 3 tries"
}

release_automation_build_number() {
    local run_number="$1"
    local offset="${2:-6}"

    [[ "$run_number" =~ '^[1-9][0-9]*$' ]] || {
        release_automation_fail "workflow run number must be a positive integer"
        return 1
    }
    [[ "$offset" =~ '^(0|[1-9][0-9]*)$' ]] || {
        release_automation_fail "build offset must be a nonnegative integer"
        return 1
    }
    print $(( run_number + offset ))
}

release_automation_beta_tag() {
    local version="$1"
    local build_number="$2"

    release_policy_valid_version "$version" || return 1
    [[ "$build_number" =~ '^[1-9][0-9]*$' ]] || return 1
    print "v$version-beta.$build_number"
}

release_automation_record_name() {
    local version="$1"
    local build_number="$2"
    print "Snip-Snap-$version-beta.$build_number.json"
}

release_automation_remote_tag_commit() {
    local release_repo="$1"
    local tag="$2"
    local refs
    local direct
    local peeled

    refs="$(git ls-remote "https://github.com/$release_repo.git" \
        "refs/tags/$tag" "refs/tags/$tag^{}")" || {
        release_automation_fail "could not inspect $tag"
        return 1
    }
    direct="$(print -r -- "$refs" | /usr/bin/awk \
        -v ref="refs/tags/$tag" '$2 == ref { print $1; exit }')"
    peeled="$(print -r -- "$refs" | /usr/bin/awk \
        -v ref="refs/tags/$tag^{}" '$2 == ref { print $1; exit }')"
    [[ -n "$peeled" || -n "$direct" ]] || {
        release_automation_fail "missing tag $tag"
        return 1
    }
    print "${peeled:-$direct}"
}

release_automation_verify_workflow_run() {
    local record_path="$1"
    local release_repo="$2"
    local expected_commit="$3"
    local run_id
    local run_attempt
    local run_json
    local jobs_json
    local schema_version
    local candidate_run_id
    local candidate_run_attempt
    local candidate_run_json
    local candidate_jobs_json
    local gh_tool="${SNIP_SNAP_GH:-gh}"

    schema_version="$(/usr/bin/plutil -extract schemaVersion raw -o - "$record_path")" || {
        release_automation_fail "the beta record has no schema version"
        return 1
    }

    run_id="$(/usr/bin/plutil -extract workflow.runID raw -o - "$record_path")" || {
        release_automation_fail "the beta record has no workflow run ID"
        return 1
    }
    run_attempt="$(/usr/bin/plutil -extract workflow.runAttempt raw -o - "$record_path")" || {
        release_automation_fail "the beta record has no workflow run attempt"
        return 1
    }
    run_json="$("$gh_tool" api "repos/$release_repo/actions/runs/$run_id")" || {
        release_automation_fail "could not read the beta workflow run"
        return 1
    }
    jobs_json="$("$gh_tool" api \
        "repos/$release_repo/actions/runs/$run_id/jobs?filter=all&per_page=100")" || {
        release_automation_fail "could not read the beta workflow jobs"
        return 1
    }
    [[ "$schema_version" == 2 || "$schema_version" == 3 ]] || {
        release_automation_fail "the beta record has an unsupported schema version"
        return 1
    }
    candidate_run_json='{}'
    candidate_jobs_json='{"jobs":[]}'
    candidate_run_attempt=0
    if [[ "$schema_version" == 3 ]]; then
        candidate_run_id="$(/usr/bin/plutil -extract candidateWorkflow.runID raw -o - "$record_path")" || {
            release_automation_fail "the beta record has no candidate workflow run ID"
            return 1
        }
        candidate_run_attempt="$(/usr/bin/plutil -extract candidateWorkflow.runAttempt raw -o - "$record_path")" || {
            release_automation_fail "the beta record has no candidate workflow run attempt"
            return 1
        }
        candidate_run_json="$("$gh_tool" api \
            "repos/$release_repo/actions/runs/$candidate_run_id")" || {
            release_automation_fail "could not read the beta candidate workflow run"
            return 1
        }
        candidate_jobs_json="$("$gh_tool" api \
            "repos/$release_repo/actions/runs/$candidate_run_id/jobs?filter=all&per_page=100")" || {
            release_automation_fail "could not read the beta candidate workflow jobs"
            return 1
        }
    fi
    /usr/bin/ruby -rjson -e '
      schema = Integer(ARGV.fetch(0), 10)
      run = JSON.parse(ARGV.fetch(1))
      jobs = JSON.parse(ARGV.fetch(2)).fetch("jobs")
      candidate_run = JSON.parse(ARGV.fetch(3))
      candidate_jobs = JSON.parse(ARGV.fetch(4)).fetch("jobs")
      expected_commit = ARGV.fetch(5)
      expected_attempt = Integer(ARGV.fetch(6), 10)
      expected_candidate_attempt = Integer(ARGV.fetch(7), 10)
      abort unless run["status"] == "completed"
      abort unless run["conclusion"] == "success"
      abort unless run["head_sha"] == expected_commit
      abort unless run["head_branch"] == "main"
      expected_event = schema == 2 ? ["push", "workflow_dispatch"] : ["workflow_run"]
      abort unless expected_event.include?(run["event"])
      abort unless run["run_attempt"] >= expected_attempt
      required = [
        schema == 2 ? "Test release source" : "Prepare release source",
        "Build signed Mac beta",
        "Upload internal TestFlight beta",
        "Publish Mac beta channels"
      ]
      abort unless required.all? do |name|
        jobs.any? { |job| job["name"] == name && job["conclusion"] == "success" }
      end
      if schema == 3
        abort unless candidate_run["head_sha"] == expected_commit
        abort unless candidate_run["head_branch"] == "main"
        abort unless ["push", "workflow_dispatch"].include?(candidate_run["event"])
        abort unless candidate_run["run_attempt"] >= expected_candidate_attempt
        # Candidates made before the build matrix had its own job ran it inside the test job.
        names = ["Test beta candidate", "Build beta candidate matrix"].select.with_index do |name, index|
          index.zero? || candidate_jobs.any? { |job| job["name"] == name }
        end
        reached = candidate_jobs.select do |job|
          names.include?(job["name"]) && job["run_attempt"] <= expected_candidate_attempt
        end
        # The recorded attempt ran at least one of them. "Re-run failed jobs" keeps a job that
        # passed earlier at its old attempt, so each job counts by its newest run up to that attempt.
        abort unless reached.any? { |job| job["run_attempt"] == expected_candidate_attempt }
        abort unless names.all? do |name|
          latest = reached.select { |job| job["name"] == name }.max_by { |job| job["run_attempt"] }
          latest && latest["conclusion"] == "success"
        end
      end
    ' "$schema_version" "$run_json" "$jobs_json" "$candidate_run_json" \
        "$candidate_jobs_json" "$expected_commit" "$run_attempt" \
        "$candidate_run_attempt" || {
        release_automation_fail "the recorded beta workflows did not pass every release job"
        return 1
    }
}

release_automation_write_record() {
    local output_path="$1"
    local version="$2"
    local build_number="$3"
    local commit="$4"
    local run_url="$5"
    local zip_path="$6"
    local dmg_path="$7"
    local run_id="$8"
    local run_attempt="$9"
    local appcast_path="${10}"
    local candidate_run_id="${11}"
    local candidate_run_attempt="${12}"
    local beta_tag
    local zip_sha
    local dmg_sha
    local enclosure

    beta_tag="$(release_automation_beta_tag "$version" "$build_number")" || return 1
    [[ "$commit" =~ '^[0-9a-f]{40}$' ]] || {
        release_automation_fail "commit must be a full Git SHA"
        return 1
    }
    [[ "$run_id" =~ '^[1-9][0-9]*$' && "$run_attempt" =~ '^[1-9][0-9]*$' ]] || {
        release_automation_fail "workflow run ID and attempt must be positive integers"
        return 1
    }
    [[ "$candidate_run_id" =~ '^[1-9][0-9]*$' &&
       "$candidate_run_attempt" =~ '^[1-9][0-9]*$' ]] || {
        release_automation_fail "candidate workflow run ID and attempt must be positive integers"
        return 1
    }
    [[ -f "$zip_path" && -f "$dmg_path" ]] || {
        release_automation_fail "release files are missing"
        return 1
    }
    zip_sha="$(/usr/bin/shasum -a 256 "$zip_path" | /usr/bin/awk '{ print $1 }')" || return 1
    dmg_sha="$(/usr/bin/shasum -a 256 "$dmg_path" | /usr/bin/awk '{ print $1 }')" || return 1
    typeset -g RELEASE_VERSION="$version"
    typeset -g RELEASE_BUILD_NUMBER="$build_number"
    enclosure="$(release_policy_release_enclosure "$appcast_path")" || {
        release_automation_fail "generated appcast has no matching enclosure"
        return 1
    }

    /usr/bin/ruby -rjson -e '
      output, version, build, commit, run_url, run_id, run_attempt,
        candidate_run_id, candidate_run_attempt, tag, zip_name, zip_sha,
        dmg_name, dmg_sha, enclosure = ARGV
      signature = enclosure[/\bsparkle:edSignature="([^"]+)"/, 1]
      length = enclosure[/\blength="([0-9]+)"/, 1]
      url = enclosure[/\burl="([^"]+)"/, 1]
      abort unless signature && length && url
      record = {
        "schemaVersion" => 3,
        "version" => version,
        "build" => Integer(build, 10),
        "commit" => commit,
        "runURL" => run_url,
        "workflow" => {
          "runID" => Integer(run_id, 10),
          "runAttempt" => Integer(run_attempt, 10),
          "macSigningResult" => "verified",
          "macNotarizationResult" => "accepted",
          "testFlightUploadResult" => "uploaded"
        },
        "candidateWorkflow" => {
          "runID" => Integer(candidate_run_id, 10),
          "runAttempt" => Integer(candidate_run_attempt, 10),
          "testResult" => "passed"
        },
        "betaTag" => tag,
        "zip" => {
          "name" => File.basename(zip_name),
          "sha256" => zip_sha,
          "length" => Integer(length, 10),
          "url" => url,
          "sparkleEdSignature" => signature
        },
        "dmg" => { "name" => File.basename(dmg_name), "sha256" => dmg_sha }
      }
      File.write(output, JSON.pretty_generate(record) + "\n")
    ' "$output_path" "$version" "$build_number" "$commit" "$run_url" \
        "$run_id" "$run_attempt" "$candidate_run_id" "$candidate_run_attempt" \
        "$beta_tag" "$zip_path" "$zip_sha" "$dmg_path" "$dmg_sha" "$enclosure"
}

release_automation_verify_record() {
    local record_path="$1"
    local version="$2"
    local build_number="$3"
    local zip_path="$4"
    local dmg_path="$5"
    local expected_commit="${6:-}"

    [[ -f "$record_path" && -f "$zip_path" && -f "$dmg_path" ]] || {
        release_automation_fail "record or release files are missing"
        return 1
    }
    /usr/bin/ruby -rjson -rdigest -e '
      record_path, version, build, zip_path, dmg_path, expected_commit = ARGV
      record = JSON.parse(File.read(record_path))
      abort unless [2, 3].include?(record["schemaVersion"])
      abort unless record["version"] == version
      abort unless record["build"] == Integer(build, 10)
      abort unless expected_commit.empty? || record["commit"] == expected_commit
      abort unless record.dig("zip", "name") == File.basename(zip_path)
      abort unless record.dig("dmg", "name") == File.basename(dmg_path)
      abort unless record.dig("zip", "sha256") == Digest::SHA256.file(zip_path).hexdigest
      abort unless record.dig("dmg", "sha256") == Digest::SHA256.file(dmg_path).hexdigest
      abort unless record.dig("zip", "length") == File.size(zip_path)
      abort unless record.dig("zip", "url").is_a?(String) && !record.dig("zip", "url").empty?
      abort unless record.dig("zip", "sparkleEdSignature").is_a?(String) &&
        !record.dig("zip", "sparkleEdSignature").empty?
      workflow = record["workflow"]
      abort unless workflow.is_a?(Hash)
      abort unless workflow["runID"].is_a?(Integer) && workflow["runID"] > 0
      abort unless workflow["runAttempt"].is_a?(Integer) && workflow["runAttempt"] > 0
      if record["schemaVersion"] == 2
        abort unless workflow["testResult"] == "passed"
      else
        candidate = record["candidateWorkflow"]
        abort unless candidate.is_a?(Hash)
        abort unless candidate["runID"].is_a?(Integer) && candidate["runID"] > 0
        abort unless candidate["runAttempt"].is_a?(Integer) && candidate["runAttempt"] > 0
        abort unless candidate["testResult"] == "passed"
      end
      abort unless workflow["macSigningResult"] == "verified"
      abort unless workflow["macNotarizationResult"] == "accepted"
      abort unless workflow["testFlightUploadResult"] == "uploaded"
    ' "$record_path" "$version" "$build_number" "$zip_path" "$dmg_path" "$expected_commit" || {
        release_automation_fail "release record does not match the tested files"
        return 1
    }
}

release_automation_verify_record_appcast() {
    local record_path="$1"
    local appcast_path="$2"
    local version="$3"
    local build_number="$4"
    local channel="${5:-beta}"
    local enclosure

    typeset -g RELEASE_VERSION="$version"
    typeset -g RELEASE_BUILD_NUMBER="$build_number"
    enclosure="$(release_policy_release_enclosure "$appcast_path")" || {
        release_automation_fail "appcast has no recorded release enclosure"
        return 1
    }
    /usr/bin/ruby -rjson -e '
      record = JSON.parse(File.read(ARGV.fetch(0)))
      enclosure = ARGV.fetch(1)
      channel = ARGV.fetch(2)
      expected_url = record.dig("zip", "url")
      if channel == "default"
        expected_url = expected_url.sub(record.fetch("betaTag"), "v#{record.fetch("version")}")
      else
        abort unless channel == "beta"
      end
      actual = {
        "length" => Integer(enclosure[/\blength="([0-9]+)"/, 1], 10),
        "url" => enclosure[/\burl="([^"]+)"/, 1],
        "sparkleEdSignature" => enclosure[/\bsparkle:edSignature="([^"]+)"/, 1]
      }
      abort unless actual.values.none?(&:nil?)
      abort unless actual["length"] == record.dig("zip", "length")
      abort unless actual["sparkleEdSignature"] == record.dig("zip", "sparkleEdSignature")
      abort unless actual["url"] == expected_url
    ' "$record_path" "$enclosure" "$channel" || {
        release_automation_fail "appcast does not match the beta record"
        return 1
    }
}

release_automation_require_appcast_channel() {
    local appcast_path="$1"
    local version="$2"
    local build_number="$3"
    local expected_channel="$4"

    /usr/bin/ruby -e '
      path, version, build, expected = ARGV
      xml = File.read(path, encoding: "UTF-8")
      item = xml.scan(/<item\b.*?<\/item>/m).find do |candidate|
        candidate.match?(/sparkle:version(?:="|>)#{Regexp.escape(build)}(?:"|<)/) &&
          candidate.match?(/sparkle:shortVersionString(?:="|>)#{Regexp.escape(version)}(?:"|<)/)
      end
      abort "appcast item not found" unless item
      channel = item[/<sparkle:channel>([^<]+)<\/sparkle:channel>/, 1]
      abort "appcast item channel does not match #{expected}" unless
        expected == "default" ? channel.nil? : channel == expected
    ' "$appcast_path" "$version" "$build_number" "$expected_channel" || {
        release_automation_fail "could not verify appcast item channel"
        return 1
    }
}

release_automation_require_matching_notes_file() {
    local published="$1" expected="$2"
    [[ ! -f "$published" ]] || /usr/bin/cmp -s "$published" "$expected" || {
        release_automation_fail "published release notes differ: ${published:t}"
        return 1
    }
}

release_automation_require_matching_notes_body() {
    local gh_command="$1" tag="$2" release_repo="$3" notes_file="$4"
    local body
    body="$("$gh_command" release view "$tag" --repo "$release_repo" --json body --jq '.body')" || return 1
    [[ "$body" == "$(<"$notes_file")" ]] || {
        release_automation_fail "the existing GitHub release notes differ"
        return 1
    }
}

release_automation_ensure_notes_asset() {
    local gh_command="$1" tag="$2" release_repo="$3" notes_file="$4" download_dir="$5"
    local asset_name="${notes_file:t}"
    local assets
    assets="$("$gh_command" release view "$tag" --repo "$release_repo" \
        --json assets --jq '.assets[].name')" || return 1
    if ! print -r -- "$assets" | /usr/bin/grep -Fxq "$asset_name"; then
        "$gh_command" release upload "$tag" "$notes_file" --repo "$release_repo" || return 1
    fi
    "$gh_command" release download "$tag" --repo "$release_repo" \
        --pattern "$asset_name" --dir "$download_dir" || return 1
    /usr/bin/cmp -s "$notes_file" "$download_dir/$asset_name" || {
        release_automation_fail "the existing iOS release notes differ"
        return 1
    }
}

release_automation_promote_appcast() {
    local input_path="$1"
    local output_path="$2"
    local version="$3"
    local build_number="$4"
    local beta_tag="$5"
    local stable_tag="v$version"

    /usr/bin/ruby -e '
      input, output, version, build, beta_tag, stable_tag = ARGV
      xml = File.read(input, encoding: "UTF-8")
      matches = 0
      beta_notes = "Snip-Snap-#{version}-beta.#{build}"
      stable_notes = "Snip-Snap-#{version}"
      promoted = xml.gsub(/<item\b.*?<\/item>/m) do |item|
        matching = item.match?(/sparkle:version(?:="|>)#{Regexp.escape(build)}(?:"|<)/) &&
          item.match?(/sparkle:shortVersionString(?:="|>)#{Regexp.escape(version)}(?:"|<)/)
        next item unless matching
        abort unless item.include?("<sparkle:channel>beta</sparkle:channel>")
        matches += 1
        item
          .sub(/\s*<sparkle:channel>beta<\/sparkle:channel>\s*/, "\n")
          .gsub(beta_tag, stable_tag)
          .gsub(beta_notes, stable_notes)
      end
      abort unless matches == 1
      File.write(output, promoted)
    ' "$input_path" "$output_path" "$version" "$build_number" "$beta_tag" "$stable_tag" || {
        release_automation_fail "could not promote the beta appcast item"
        return 1
    }
}
