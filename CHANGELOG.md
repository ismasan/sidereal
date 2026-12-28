## [Unreleased]

- The `sidereal.sse.compression` component sets how SSE responses are compressed: `true`,
  `false`, or a list of encodings with their options. The default is now
  `[[:br, { quality: 4 }], :gzip]`: Brotli used quality 11, which took about 70ms of CPU
  for a 57KB page's first render, against 0.3ms, for output about 20% smaller.
- The layout opens a page's live updates with `@post`, not `@get`, so the page's signals
  come in the body, however large. `Page::OPEN_STREAM` is the expression that opens the
  stream again with the signals as they are now, for a page that renders from them.
  Overrides of `Page.stream` find them in `sse.signals`. `GET /_updates/<token>` still works.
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
