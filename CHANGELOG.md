# Changelog

## 0.1.13 — 2026-12-28

### Changed

- Advertise WhatsApp Web `2.3000.1060947332` during registration and login.
- Regenerate the protocol modules from whatsmeow `64f7de6` and use the renamed
  `WAWebProtobufsCert` package for Noise certificates.
- Recheck older service worker revisions during a rollout. Newer revisions
  and changes to monitored protocol files still fail the weekly check.

## 0.1.12 — 2026-12-21

### Changed

- Advertise WhatsApp Web `2.3000.1060181872` during registration and login.
  The Web page and service worker both reported this revision.
- Advance the weekly protocol check to whatsmeow `c25a935` after reviewing
  its SQL store cleanup. The protocol files are unchanged.

### Fixed

- Keep the sender's device number when resolving a stored phone number and
  LID pair so group messages can use the existing sender key. Learn the pair
  when a phone-number sender or participant supplies its LID.
- Send a single `peer_msg` receipt for messages marked `category="peer"`
  from another device on the same account, including messages of type `text`.

## 0.1.11 — 2026-12-17

### Changed

- Advertise WhatsApp Web `2.3000.1059559109` during registration and login,
  verified against the page and service worker.
- Advance the weekly protocol check to whatsmeow `6986d87` and regenerate
  826 Protox modules for messaging, history, app state and the client payload.
- Update the documentation dependency Earmark Parser to 1.4.48.

### Fixed

- Decode colons in packed binary stanza values.
- Surface phone-number pairing code refresh requests for the active pairing
  reference. Applications can request a replacement without another push
  notification.

## 0.1.10 — 2026-12-15

### Changed

- Update the default WhatsApp Web version for registration and login to
  `2.3000.1059123268`, verified on the Web page and its service worker.
- Advance the weekly protocol check to whatsmeow `46e3a36` after reviewing
  its change to sticker pack URLs. The protobuf schemas and token dictionary
  are unchanged.

## 0.1.9 — 2026-12-12

### Added

- Look up a retained message with `ExWapp.get_message/3`. Resume local history
  pages and streams with `cursor: message` or `cursor: {timestamp, id}` in
  either order. The offline testing transport also supports streaming.

### Changed

- Seek directly to history cursors in both built-in stores. Offset reads now
  skip ETS keys without decompressing and copying skipped message bodies.
- Collect structured content, album IDs and wrapper flags in one traversal.
- Update the default client version to `2.3000.1058754347`, verified on the
  WhatsApp Web page and service worker. Check the live revision and the
  whatsmeow snapshot independently in the weekly protocol report.
- Review whatsmeow `c9d56b9`. All 798 regenerated Protox modules are unchanged.
- Update WebSockex to 0.5.2.
- Raise the maintained-code coverage threshold from 94% to 95%.

### Fixed

- Request direct-message prekeys using confirmed LID mappings, including
  linked devices and individual retries. Preserve the selected chat address
  and every recipient device, even when its device number matches our own.
- Keep queued commands in order when a transport call exits during reconnect.
- Honor string-keyed client version maps in application and session settings.
  Reject components larger than 32 bits before they can be truncated in the
  handshake and invalidate the registration hash.
- Decode text and media inside bot forwards and invocations in live messages
  and imported history. Expose `content.bot_forwarded?` and `content.bot_invoke?`
  alongside existing spoiler and album metadata.

## 0.1.8 — 2026-12-03

### Added

- Send polls and authenticated votes, edit and revoke your own messages, and
  send image/video albums. Incoming events expose the poll, vote, edit target,
  revocation target or album association.
- Create and manage groups through `ExWapp.Groups`, including participant
  roles, membership, descriptions, subjects and administrator permissions.
- Test bots offline with `ExWapp.Testing`, including incoming events, captured
  sends and an isolated in-memory chat history.
- Set `max_concurrency` per session. The default remains 32 supervised tasks.
- Exercise the latest permitted Hex dependency versions every week and audit
  the locked dependencies for security advisories daily in GitHub Actions.

### Changed

- Verify the WhatsApp Web client version `2.3000.1054751086` against whatsmeow
  `f9f3b1a`. Regenerating the protobufs reproduced all 798 checked-in modules.
- Update ExDoc to 0.40.5 and the transitive telemetry dependency to 1.4.3.
- Check the upstream client version and protocol changes weekly in GitHub Actions.
- Raise the maintained-code coverage threshold to 94%.
- Bound pending Signal lock acquisitions per key and across the coordinator.
  Move media retry handling out of the session worker.

### Fixed

- Acknowledge `view_once` and `sender_drop` placeholders without requesting
  the unavailable message from the primary device.
- Decode text and media inside group mentions, spoilers and audio stickers
  in live messages and imported history. Expose `content.spoiler?` so clients
  can hide spoiler previews.
- Accept matching encrypted and plaintext SHA-256 fields on unencrypted media
  downloads when the caller enables `allow_plaintext`. Verify the downloaded
  bytes against the declared hash and length.

## 0.1.7 — 2026-11-23

### Changed

- Update the default WhatsApp Web client version to `2.3000.1054751086` and
  regenerate 798 Protox modules from whatsmeow `19d6135`, verified on 2026-11-23.

### Fixed

- Preserve stored app-state keys when a key share carries different data for
  the same key ID.
- Preserve `hosted.lid` device addresses when converting between wire and
  string JIDs.
- Close the WebSocket after a 10-second socket send timeout so the session
  can reconnect.

## 0.1.6 — 2026-11-12

### Added

- `send_video/4` and `send_sticker/4`, with encrypted upload/download, typed
  incoming media references, MP4 GIF playback and animated WebP metadata.
- `send_reaction/5` for direct chats and groups, including removal with empty
  text and typed incoming reaction events that preserve the target message key.
- `request_history/4` for requesting messages preceding a known anchor from
  the primary device. Requests use encrypted peer routing; received history is
  imported asynchronously through the existing history pipeline.

### Changed

- Align the default WhatsApp Web version with whatsmeow `c88388f` at
  `2.3000.1052556849`, verified on 2026-11-12. Regenerate 781 Protox modules.
- Adopt the new omitted-conversation history metadata and renamed community
  nesting enum values; preserve older history fields as unknown wire data.
- Update Dialyxir to 1.4.9 and align direct dependency minimums with the latest
  stable Hex releases. All 17 locked direct and transitive dependencies were
  checked against the registry on 2026-11-12.

### Fixed

- Accept `message_id` in grouped receipts and honor per-participant receipt
  types, retaining upstream precedence and inheritance behavior.
- Preserve a delivered/read verdict when a retry fails late, and retain a
  caller-owned ETS store when its creating process exits normally.

### Hardening

- Preserve original protobufs and IDs in retries and self-chat fallback; keep
  rehydrated/history reactions and media, and reject synthetic history anchors.
- Apply ACK-driven safety, persisted quota/cool-off state, bounded delayed sends,
  send deadlines, retry admission, history cooldowns and operation limits.
- Stop automatic reconnect on stream replacement; reject concurrent sessions
  using one built-in store in the same BEAM node.
- Bound verified HTTPS media IO and history inflation; add indexed message-ID
  lookups and opt-in incremental history with migration backup and crash recovery.
- Add regression cases for media validation, recovery content, history,
  persistence, retention and safety. Update HTTPS fixture expectations.

### Validation

- 1,239 passing tests and 90.44% maintained-code coverage on Elixir 1.20.4 /
  OTP 29.1.1. Generated protocol modules remain excluded from coverage; the
  90% threshold and static-analysis checks were not relaxed.
- Formatting, warnings-as-errors compilation, strict Credo and documentation
  generation pass. Dialyzer reports zero errors and zero skipped warnings.
- Public facade, client API, message builders and media helpers have documented
  functions and type specifications. Internal helpers keep their implementation
  API hidden and include the new type specifications.
- Hex package construction, archive-content inspection and publish dry run pass.
  Publishing to Hex remains a separate maintainer action.
- The maintainer also reported a successful manual run of the companion demo
  with no observed errors. Automated protocol tests use local peers; they do not
  exercise a live WhatsApp account.

## 0.1.5 — 2026-10-25

### Changed

- Remove the bundled QR package and its five transitive dependencies. Applications
  render the pairing payload themselves or provide an `ExWapp.QR.Renderer` to the
  Live helper through `:qr_renderer` and `:qr_options`.
- Make ExWapp instrumentation opt-in through `:telemetry_adapter`. The Erlang
  `:telemetry` module or a custom `ExWapp.Telemetry.Adapter` can be selected.
  ExWapp no longer declares a direct telemetry dependency; WebSockex still has
  its own transitive dependency and emits its own events.
- Upgrade Protox from 1.7.8 to 2.1.0 and regenerate the same 772-module WhatsApp
  schema snapshot at whatsmeow `b2b1e71`. Adapt internal encoders to the new
  return values and use the generator's typespecs. This removes Decimal from
  the dependency tree without changing the client API or protocol schema.
- Upgrade Phoenix.PubSub to 2.4.1, Ed25519 to 1.5.2, Dialyxir to 1.4.8,
  ExDoc to 0.40.4, and Makeup to 1.2.3.

### Fixed

- Recognize the account's paired LID when handling own-device protocol messages
  and normalize PN/LID mappings so app-state keys and history can be ingested.
- Preserve completed post-auth activation when prekey responses arrive late,
  avoiding duplicate passive activation and digest requests.
- Normalize newsletter status senders when incoming nodes contain structured JIDs.
- Extend `download_media/3` to authenticate and decrypt history-sync blobs with
  the history-specific key derivation and media URL type. The built-in session
  downloads received chunks in supervised tasks, decompresses and imports them,
  and reports completion or failure through lifecycle events. Disconnects
  cancel pending tasks; duplicate imports retain message IDs and newer live
  chat timestamps.
- Return QR rendering and file-write failures immediately, release the helper's
  QR subscription, and avoid printing the pairing payload on failure.
- Route client and policy metrics through the configured instrumentation adapter
  and isolate backend failures from protocol operations.
- Preserve direct signed-identity pairing with Protox 2's unknown-wire-field
  behavior while still rejecting bad HMACs and invalid account signatures.

### Validation

- 1,204 passing tests and 91.51% maintained-code coverage on Elixir 1.20.4 /
  OTP 29.1.1. History blob downloads, integrity failures, persistence failures,
  disconnect cancellation, QR renderers and optional telemetry have regression
  coverage using local peers only.
- Compare Ed25519 1.5.2 with OTP on libsignal vectors, generated XEdDSA signatures
  and signed prekeys, both sign bits, tampering and malformed inputs. Keep the
  dependency: noncanonical `S + L` signatures and error contracts differ.

[Full changes](https://github.com/elchemista/ex_wapp/compare/v0.1.4...v0.1.5)

## 0.1.4 — 2026-10-18

### Changed

- Update the default WhatsApp Web version to `2.3000.1050728964`, verified
  against whatsmeow `b2b1e71` on 2026-10-18.
- Regenerate the protobuf snapshot, including audio stickers, location requests,
  shared-device contact keys, history restrictions, community settings and new
  device capabilities. Internal wallpaper colors now follow upstream's
  `fixed32` ARGB representation; new wire fixtures verify the changed types.
- Allow `UPSTREAM_REF=<commit>` in the proto updater for reproducible snapshots,
  preserve local upstream edits and include all proto wire suites in its checks.

### Fixed

- Honor `state="false"` on incoming prekey messages without replacing or
  advancing existing Signal sessions, pending aliases or persisted sessions.
  Consume one-time prekeys only after successful decryption; keep established
  sessions intact when a stateless message fails authentication.
- Prevent receipt, notification and call ACKs from changing the status of a
  message with the same ID. Only message-class ACKs carry a delivery verdict.

### Validation

- 1,101 passing tests and 90.03% maintained-code coverage on Elixir 1.20.4 /
  OTP 29.1.1. Validation uses local protocol peers, without a live WhatsApp account.
- Add authenticated stateless-prekey tests for map and ETS stores, ACK ID
  collision tests and independent protoc wire fixtures for the October schema.
- Verify existing handling of split encrypted frames, malformed stanza tags
  and group `participant_pn` aliases without an addressing-mode hint.

[Full changes](https://github.com/elchemista/ex_wapp/compare/v0.1.3...v0.1.4)

## 0.1.3 — 2026-09-10

### Changed

- Update the default WhatsApp Web version to `2.3000.1047068806`, verified
  against whatsmeow `9ec8f76` on 2026-09-09.
- Refresh the generated protobuf modules with additive upstream schema changes
  for ACP2, newsletters, video, AI, business and device capabilities. These
  changes extend wire compatibility; they do not introduce new public APIs.
- Enforce 90% coverage for maintained code, with the existing exclusion for
  generated protobuf modules unchanged.

### Fixed

- Start the diagnostic WebSocket transport with a valid WebSockex connection
  callback and close its socket when disconnecting.
- Use the configured client version consistently in the diagnostic Noise payload.
- Parse decoded binary prekey bundles and preserve device IDs in peer JIDs.
- Replace existing message IDs correctly in custom store adapters and migrate
  legacy message lists without resurrecting deleted messages.
- Return an error from `ExWapp.Binary.encode/1` for invalid node shapes.
- Report invalid media retry keys explicitly and complete session cleanup when
  a store flush raises, throws or exits.

### Validation

- 1,081 passing tests, including authenticated Noise and Signal exchanges, local
  HTTP/HTTPS and WebSocket servers, persistence recovery and failure injection.
- 90% maintained-code coverage. Protocol tests run without a WhatsApp account;
  live interoperability remains dependent on WhatsApp's private protocol.

[Full changes](https://github.com/elchemista/ex_wapp/compare/v0.1.2...v0.1.3)
