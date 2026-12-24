## [Unreleased]

- `Page.not_found(page)` marks a page `load` returns, so its route answers 404 while
  still rendering it. `App#component` defaults its status to the page's `http_status`.
- A page that names no channels gets a live reload stream token that isn't bound to a
  session, so rendering it no longer starts one, and its HTML is the same in every session.
- Wildcard subscriptions no longer match private channels, those under `sidereal.sessions.`
  and `sidereal.streams.`. A page on `>` used to receive every session's notifications.
  Subscribe to a private channel by its exact name. A pubsub backend that matches
  wildcards itself, without `PubSub::Pattern.compile`, must leave these out too.
- Requires plumb 0.4 and sourced-message 0.4, whose codecs encode Hash keys as Strings.
  `FormsCodec#encode_payload` now returns a String-keyed hash, and command form fields
  (`form_value`, `payload_fields`) read it by String key.

## [0.1.0] - 2026-03-22

- Initial release
