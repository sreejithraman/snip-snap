# 0035: Preview links in saved snips on the device

## Context

A snip's links show as raw addresses, which say little about where they lead. Showing a title and icon means loading the page, and the website sees that visit. Snip Snap has no server that could load pages for the user.

## Decision

Show each snip's first two links as pills under its date, and the rest behind a count. A pill shows the page's title and icon, or the site name while there is no preview. Pills open the link and never select or edit the snip.

Load each page with Apple's Link Presentation framework, once per device, when its row is first created. On the Mac that can happen while the panel is hidden, for example when an agent adds a snip. Keep the title and a small icon in the caches directory, with no limit, because dropping one would mean another visit. Don't sync previews. A page that gives nothing, or a site that refuses the connection, is tried again after a day. A load that fails because the device is offline isn't remembered. For YouTube links, also ask YouTube's oEmbed address for the title, because Link Presentation returns the channel's name.

Never load links from clipboard history, links without HTTPS, or local addresses. Skip links whose parameters or fragment suggest a sign-in, a signature or a single use, because loading one could spend it. This is a precaution, not a guarantee: it can't recognize a secret in a link's path, or see where a link redirects, because Link Presentation follows redirects itself.

Turn previews on by default. The Settings switch stops all loading and deletes saved previews. A page already underway is cancelled, though Link Presentation can take a few seconds to stop. Links then show by site name.

## Consequences

Websites can see that a device visited a saved link. The privacy policy and App Store privacy answers must say so before release. Two devices that share a library each visit a link once. If the system clears caches, links load again when shown.
