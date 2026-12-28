# Protocol reference

This is a maintainer reference for the private multi-device protocol behavior
implemented and tested by ExWapp. It is not an official WhatsApp specification.
Remote behavior can change without notice, so source code, wire fixtures, and
live validation take precedence when they disagree with this document.

Application developers should not build against the modules described here.
The only supported application boundary is the `ExWapp` facade operating on a
`%ExWapp.Client{}`.

## Upstream review for ExWapp 0.1.13

On 2026-12-28, [WhatsApp Web](https://web.whatsapp.com/) and its
[service worker](https://web.whatsapp.com/sw.js) both served revision
`1060947332`. ExWapp advertises `2.3000.1060947332` during registration and
login. The [whatsmeow default](https://github.com/tulir/whatsmeow/blob/64f7de68a738bd9960b30bad8072fb460454f478/store/clientpayload.go)
is `2.3000.1060380832`.

The [upstream changes since 0.1.12](https://github.com/tulir/whatsmeow/compare/c25a935279157a7ea707528172a61b84a3709eee...64f7de68a738bd9960b30bad8072fb460454f478)
rename the certificate package to `WAWebProtobufsCert`. The client hello now
shares an optional authentication profile with the certificate details.
ExWapp keeps its existing handshake and signature checks. The 837 generated
modules also include fields for chat mode history, service calls, UPI QR
images and WASA pairing. The upstream scheduled message handlers and the
standalone AI TEE schema are outside ExWapp's current feature set.

Run `scripts/update_wa_protos.sh` to refresh from upstream `main`. To reproduce
the reviewed snapshot, pin the commit when running the updater.

```bash
UPSTREAM_REF=64f7de68a738bd9960b30bad8072fb460454f478 scripts/update_wa_protos.sh
```

The updater refuses to overwrite tracked changes in the upstream checkout.
`SKIP_FETCH=1` uses that checkout directly. The updater runs E2E, media,
history, sync-action and snapshot wire tests. Run the full suite and
maintained-code coverage afterward. Live pairing requires a WhatsApp account.

## Upstream review for ExWapp 0.1.12

On 2026-12-21, [WhatsApp Web](https://web.whatsapp.com/) and its
[service worker](https://web.whatsapp.com/sw.js) both reported `client_revision`
`1060181872`. ExWapp advertises `2.3000.1060181872` during registration and login.
The [whatsmeow default](https://github.com/tulir/whatsmeow/blob/c25a935279157a7ea707528172a61b84a3709eee/store/clientpayload.go)
remains `2.3000.1059353698`. The only [upstream change since 0.1.11](https://github.com/tulir/whatsmeow/pull/1427)
scopes SQL cleanup to one device. The protocol files are unchanged.

Two reports prompted additional interoperability tests in ExWapp.

- [Group messages after a switch to LID addressing](https://github.com/tulir/whatsmeow/issues/1384).
  When a group participant sends from a LID and the envelope omits the phone
  number, ExWapp also looks for the sender key under the matching phone number
  with the same device suffix. This lookup requires a stored mapping that
  agrees in both directions.
- [Peer receipts](https://github.com/tulir/whatsmeow/issues/1364).
  A message from another device on this account can carry `category="peer"`
  and `type="text"`. The delivery receipt uses `peer_msg` in that case.
  Ordinary sent-message copies still receive `sender`.

## Upstream review for ExWapp 0.1.11

On 2026-12-17, both the WhatsApp Web page and its service worker reported
`client_revision` `1059559109`. ExWapp advertises `2.3000.1059559109` during
registration and login. The compiled whatsmeow default is `2.3000.1059353698`.
[WhatsApp Web](https://web.whatsapp.com/) · [Service worker](https://web.whatsapp.com/sw.js) · [whatsmeow client payload](https://github.com/tulir/whatsmeow/blob/6986d8707c02e6ddda2962e6acc32cfe9d84243f/store/clientpayload.go)

The upstream changes add draft synchronization, history metadata, app-state
actions for labels and chat folders, and extra client platform values. The
826 generated modules cover the schema entrypoints used by ExWapp and their
imports. Standalone AI TEE, attestation, group encryption key, Armadillo and
Labyrinth schemas are outside those entrypoints. ExWapp also decodes `:` in
packed `NIBBLE_8` values and surfaces phone pairing refresh requests tied to
the active registration reference.
[Upstream changes since 0.1.10](https://github.com/tulir/whatsmeow/compare/46e3a362c91994df9abbec43137b466f8ba323f0...6986d8707c02e6ddda2962e6acc32cfe9d84243f)

## Upstream review for ExWapp 0.1.10

ExWapp advertises `2.3000.1059123268` during registration and login. On
2026-12-15 both [WhatsApp Web](https://web.whatsapp.com/) and its
[service worker](https://web.whatsapp.com/sw.js) reported `client_revision`
`1059123268`. The [whatsmeow default](https://github.com/tulir/whatsmeow/blob/46e3a362c91994df9abbec43137b466f8ba323f0/store/clientpayload.go)
remained `2.3000.1054751086`.

The [upstream change since 0.1.9](https://github.com/tulir/whatsmeow/compare/c9d56b97bb4c442a549805dc8421e097ad3f72f5...46e3a362c91994df9abbec43137b466f8ba323f0)
escapes the sticker pack ID in the query string built by `FetchStickerPack`.
ExWapp does not call that endpoint. The protobuf definitions and binary token
dictionary are unchanged.

## Weekly protocol check

The **WhatsApp protocol check** workflow runs every Monday at 06:17 UTC and
can also be started from the Actions tab. Run `python3 scripts/check_protocol.py`
locally for the same report. The script checks two independent sources.

- It compares whatsmeow's `main` with `REVIEWED` in the script. It monitors the
  client payload, protobuf sources, binary token dictionary and selected
  handlers. Review the linked diff and regenerate affected schemas before
  advancing the commit.
- It compares the service worker's live revision with the default in
  `ExWapp.Config`. During a rollout the worker may still serve an older build.
  If the revision is older, the check retries up to twice and uses the highest
  revision observed. A newer revision fails immediately. When the versions
  differ, confirm the revision on the WhatsApp Web
  page, then update the default and its verification date together. Test
  registration and login with `mix test test/noise_client_payload_test.exs`.

Differences or a failed fetch make the job fail. The report shows whatsmeow's
compiled version separately so a difference between the two upstream sources
can be reviewed.

## Upstream review for ExWapp 0.1.9

ExWapp 0.1.9 advertised `2.3000.1058754347` during registration and login. On
2026-12-12 both [WhatsApp Web](https://web.whatsapp.com/) and its
[service worker](https://web.whatsapp.com/sw.js) reported `client_revision`
`1058754347`. This follows [whatsmeow's GetLatestVersion](https://github.com/tulir/whatsmeow/blob/c9d56b97bb4c442a549805dc8421e097ad3f72f5/update.go).
Its [compiled default](https://github.com/tulir/whatsmeow/blob/c9d56b97bb4c442a549805dc8421e097ad3f72f5/store/clientpayload.go)
was still `2.3000.1054751086`. ExWapp pins the reviewed Web version so
connections require no extra HTTP request.

The [upstream changes since 0.1.8](https://github.com/tulir/whatsmeow/compare/f9f3b1a41006e943fb35f90a72958c2415ec9a9c...c9d56b97bb4c442a549805dc8421e097ad3f72f5)
add support for unwrapping bot forwards and sending metadata-only Facebook
messages. ExWapp now reads bot forwards and invocations through the same
decoder for live messages and history. The Facebook send path is outside
ExWapp's scope. The token dictionary is unchanged and Protox 2.1.0 reproduced
all 798 checked-in modules.

## Upstream review for ExWapp 0.1.8

On 2026-12-03, whatsmeow still advertised `2.3000.1054751086` for the
handshake. ExWapp 0.1.8 used that default. The live
WhatsApp Web service worker reported client revision `1057109637` on the same
day. [Pinned client payload](https://github.com/tulir/whatsmeow/blob/f9f3b1a41006e943fb35f90a72958c2415ec9a9c/store/clientpayload.go) · [WhatsApp Web service worker](https://web.whatsapp.com/sw.js)

The upstream protobuf definitions and binary token dictionary match the
0.1.7 snapshot. Regenerating with Protox 2.1.0 produced the same 798 files.
The intervening upstream changes relevant to this patch cover unavailable
message requests, wrapped message content and plaintext media hashes.
[Upstream changes since 0.1.7](https://github.com/tulir/whatsmeow/compare/19d61352436f3aeb21ad2cf93c2e3599ac409415...f9f3b1a41006e943fb35f90a72958c2415ec9a9c)

## Upstream snapshot in ExWapp 0.1.7

The default WhatsApp Web version was `2.3000.1054751086`, verified against
[whatsmeow `19d6135`](https://github.com/tulir/whatsmeow/blob/19d61352436f3aeb21ad2cf93c2e3599ac409415/store/clientpayload.go)
(commit dated 2026-11-16). The 798 generated Protox modules use that checkout.
The [schema changes](https://github.com/tulir/whatsmeow/compare/c88388f983b4bc43dfd0bcc2b46969fcde82d61f...19d61352436f3aeb21ad2cf93c2e3599ac409415)
add group root-key metadata, instant video and payment details, and extend
poll replay metadata, event RSVP metadata and the client payload. The binary
token dictionary matches the previous snapshot.

Amarula's `update_wa_version.exs --check` read `2.3000.1055865300` from the
WhatsApp Web service worker on 2026-11-23. The built-in version follows the
same upstream snapshot as the protobuf schemas.

## Upstream snapshot in ExWapp 0.1.6

ExWapp 0.1.6 shipped with WhatsApp Web version `2.3000.1052556849`, verified
on 2026-11-12 against
[whatsmeow `c88388f`](https://github.com/tulir/whatsmeow/tree/c88388f983b4bc43dfd0bcc2b46969fcde82d61f)
(commit dated 2026-11-10). Its 781 generated Protox modules used that checkout.
The [changes since the October snapshot](https://github.com/tulir/whatsmeow/compare/b2b1e71d45e2ff171153b025b5a42f475bb30ef8...c88388f983b4bc43dfd0bcc2b46969fcde82d61f)
include recent-conversation history requests, music lyrics with word timings,
HD media auto-download settings, Hatch CVM secrets, bot interjection metadata,
business AI onboarding capabilities, and smart display/speaker device types.

Two schema changes need attention for users of internal generated modules:

- `HistorySync` fields 23/24 (`omittedConversations` and
  `omittedConversationsProvided`) are removed. Fields 25/26 now carry
  `omittedConversationMetadata` and `omittedConversationMetadataSnapshotID`.
  `OmittedConversationMetadata` replaces `RecoverableHistoryConversation`.
  October fixtures verify old fields remain preserved as unknown wire fields;
  independent November protoc fixtures verify the new representation. The
  public history projection did not consume the removed fields.
- Community nesting enum numbers remain 0/1/2, but names become
  `PLATFORM_DEFAULT`, `NESTED`, and `UNNESTED`.

These schema updates do not introduce public APIs for every new feature.
The binary token dictionary is unchanged. Armadillo, Labyrinth/WASM and Hatch
attestation schemas remain outside the generated entrypoints.

The external version scanners in `send_via` and `vext` both confirmed the
whatsmeow version above. Amarula's `update_wa_version.exs --check` also read
`2.3000.1054270628` from the live WhatsApp service worker on 2026-11-12.
The release followed the whatsmeow snapshot. The older `check-update` endpoint
returned `2.2413.51`.

### Public feature additions in 0.1.6

- Video and WebP sticker send/receive/download reuse the existing media and
  Signal pipelines. Video uses `WhatsApp Video Keys` and the `video` upload
  path; stickers use `WhatsApp Image Keys` and the `image` upload path, while
  their encrypted stanza `mediatype` is `sticker`. This follows the pinned
  [media mapping](https://github.com/tulir/whatsmeow/blob/c88388f983b4bc43dfd0bcc2b46969fcde82d61f/download.go).
- Reactions preserve explicit target `fromMe` and group participant identity.
  They use `type="reaction"`, encrypted-node `decrypt-fail="hide"`, and
  `edit="7"` when removing a reaction with empty text. Received reactions are
  canonical `:reaction` content and retain the target key without replacing
  the target message. Newsletter reactions are not supported by this API.
- `request_history/4` sends `HISTORY_SYNC_ON_DEMAND` to the primary device,
  with `category="peer"`, `push_priority="high_force"` and
  `privacy_sensitive="1"`. Despite its name, `oldestMsgTimestampMS` contains
  Unix seconds, as in the pinned
  [history request builder](https://github.com/tulir/whatsmeow/blob/c88388f983b4bc43dfd0bcc2b46969fcde82d61f/send.go).
  The returned request ID is not a completion confirmation. Responses reuse
  existing inline/blob history ingestion. No automatic pagination is performed.

### November runtime review

- Ported grouped-receipt `message_id` fallback (nonempty `key` takes priority)
  and per-participant receipt types. Missing, empty or `delivery` types inherit
  the outer receipt type, matching upstream. Regression coverage includes both
  attribute names and mixed participant types.
- Contact REMOVE mutations are already handled locally, though ExWapp deletes
  the contact rather than only clearing the stored contact name as upstream does.
- Follow-up: honor app-state IQ 429 `backoff` per collection. ExWapp currently
  returns the error but does not remember the server's cooldown across fetches.
- Follow-up: upstream accepts an LTHash mismatch only for contiguous patches
  with nonempty local state and a valid patch MAC. ExWapp retains strict MAC
  validation and snapshot recovery; this can cause extra resyncs. No integrity
  check was relaxed in this update.
- Upstream also changes Go event-buffer/ACK sequencing, unified sessions,
  membership approval parsing, verified business names and upload helpers.
  These are not automatically implemented by schema regeneration and should be
  assessed separately when extending the corresponding ExWapp capabilities.

### October runtime fix review

| Upstream change | ExWapp result |
| --- | --- |
| [Stateless prekey messages](https://github.com/tulir/whatsmeow/commit/f376da2) | Ported: `pkmsg` with `state="false"` decrypts without creating, replacing or advancing stored Signal sessions or pending aliases. Authenticated one-time prekeys are still consumed; failed stateless messages do not reset existing sessions. Tested with map and ETS stores. |
| [ACK correlation report, PR #1264](https://github.com/tulir/whatsmeow/pull/1264) | At the October review, the upstream PR remained open. Local regression testing exposed an analogous stored-status bug: receipt, notification and call ACKs could update a message sharing their ID. Only `class="message"` now updates message status. This is a local fix, not an import of the Go waiter API. |
| [Split frame lengths](https://github.com/tulir/whatsmeow/commit/f331563) | Already handled by `Transport.Frame`: the three-byte length prefix is excluded from payload size. Existing encrypted transport tests exercise header, length, ciphertext and coalesced-frame splits. |
| [Malformed stanza tags](https://github.com/tulir/whatsmeow/commit/bb54a07) | Already rejected by the binary decoder. A JID token used as a stanza tag now has explicit regression coverage. |
| [Prefer participant phone-number aliases](https://github.com/tulir/whatsmeow/commit/19c6103) | Envelope handling already accepts `participant_pn` without an addressing-mode hint. Added group LID mapping and device-candidate coverage. |
| [App-state fetch failures](https://github.com/tulir/whatsmeow/commit/3bc895e) | Initial sync already aggregates fetch failures and emits a failed lifecycle event. |

Upstream also changed Muse/WASA bot encryption and root-secret storage,
newsletter live updates, blocklist hashes, group permission checks, Messenger
cache invalidation and Go-specific socket, dependency and JSON behavior. Those
features and implementations are not provided by the current public ExWapp
facade; protobuf regeneration does not implement them. The experimental
[`companion_reg_refresh` notification](https://github.com/tulir/whatsmeow/commit/9ec8f76db5f17712efc34a29b684a80d2dcb4aaf)
and ADV-secret QR rotation are still unimplemented.

To reproduce the ExWapp 0.1.6 snapshot, run:

```bash
UPSTREAM_REF=c88388f983b4bc43dfd0bcc2b46969fcde82d61f scripts/update_wa_protos.sh
```

## Addressing and identity

### JID families

| Kind | Example | Primary use |
| --- | --- | --- |
| Phone number (PN) | `15550001111@s.whatsapp.net` | User-facing identity and server queries |
| PN device | `15550001111:2@s.whatsapp.net` | One linked device in the PN family |
| Linked identity (LID) | `203139403767907@lid` | Linked identity and Signal state |
| LID device | `203139403767907:2@lid` | One linked device in the LID family |
| Group | `120363043214477337@g.us` | Group conversation |

The public chat identity is device-stripped. A participant or encryption target
may retain its device suffix.

### Wire identity and Signal identity

The JID placed in a binary-node attribute is not always the key used to locate
Signal state. ExWapp resolves two related values:

- the **wire JID**, used in server-facing nodes and participant fanout;
- the **Signal JID**, used for peer-session storage and encryption.

PN-to-LID mappings can arrive from device discovery, inbound stanza attributes,
and history synchronization. The store retains both directions. Session lookup
checks deterministic aliases rather than blindly replacing every PN with a LID.

A direct-message stanza uses one addressing family. If the outer destination is
PN, every participant `<to jid>` is PN; if it is LID, every participant is LID.
The final message-node boundary removes and reports any mixed-family target.

## Device discovery and prekeys

### Device discovery

Device discovery uses an IQ in the `usync` namespace. A message-context query
includes the recipient and the sender identity when they differ. Each response
user can contain several devices; a device ID is combined with its parent user
to reconstruct the target JID.

The current linked device is known to topology calculations but excluded from
the encryption targets. Returned PN/LID mappings are stored before session
selection and encryption.

Discovery results are cached. A topology/hash mismatch or session-repair path
can evict the affected entries so a later send queries current devices.

### Peer prekey fetch

Missing peer sessions trigger an IQ in the `encrypt` namespace. Batch fetch is
preferred, with an individual fallback for targets whose bundles were missing
from the batch response. The request uses concrete wire device JIDs; session
creation then aliases the wire and mapped Signal identities deterministically.

Normal sends reuse an existing compatible session. Repair paths intentionally
discard stale peer sessions before obtaining fresh key material. Direct
self-chat also reuses its valid own-device sessions instead of opening a new
prekey session for every message.

### Local prekey durability

Publishing local prekeys is a durable two-phase operation:

1. reserve IDs and store both private and public material;
2. advance the local allocator and flush the store;
3. only after a successful flush, enqueue the upload IQ;
4. mark the reservation uploaded when the server acknowledges it;
5. retain unacknowledged reservations for reuse after timeout or reconnect.

ExWapp refuses to advertise public halves whose private halves are not durable.
It also maintains a high-water mark for advertised IDs so a restored older
snapshot cannot issue different key material under an ID the server may still
serve.

## Signal wire envelopes

Application message protobuf bytes are padded before Signal encryption. The
current implementation uses a non-zero random padding length and appends that
length as every padding byte.

| Node `type` | Signal envelope | Use |
| --- | --- | --- |
| `pkmsg` | PreKeySignalMessage | Opens a peer session from prekey material |
| `msg` | SignalMessage | Advances an established peer ratchet |
| `skmsg` | SenderKeyMessage | Carries group ciphertext |

The peer-session envelopes use the Signal version byte followed by their
encoded message. An established Signal message authenticates its header and
ciphertext with the truncated message MAC. Group sender-key messages carry
their signature as defined by the sender-key wire format.

Ratchet mutation is serialized by peer/device key. A fresh inbound prekey
session is persisted before its one-time prekey is removed. A bounded set of
retained sessions is indexed by initiator base key so delayed messages can be
routed to the ratchet that consumed them. When a retained session successfully
decrypts a current peer message, it is promoted back to the current slot.

## Direct-message fanout

A direct send produces two protobuf payload forms:

- recipient devices receive the original message;
- the sender's other devices receive a DeviceSentMessage (DSM) containing the
  original message and base destination JID.

The current device is excluded. In a self-chat, all other devices are own
devices and therefore receive DSM payloads.

The high-level sequence is:

1. build the original message and DSM payload;
2. discover recipient and own devices;
3. persist any PN/LID mappings;
4. select existing sessions and fetch missing bundles;
5. encrypt the correct payload independently for every target;
6. canonicalize target JIDs to the outer destination family;
7. build participant nodes and optional identity/token children;
8. enqueue the binary node for Noise transport.

### Message identifier

Generated outgoing IDs have 22 characters:

```text
3EB0 + UPPER_HEX(first 9 bytes of SHA256(timestamp || own-user@c.us || random16))
```

Retry and session repair preserve the original ID.

### Direct-message node

```xml
<message id="3EB0..." type="text" to="recipient@s.whatsapp.net">
  <participants>
    <to jid="recipient:0@s.whatsapp.net">
      <enc v="2" type="pkmsg">...</enc>
    </to>
    <to jid="recipient:2@s.whatsapp.net">
      <enc v="2" type="msg">...</enc>
    </to>
    <to jid="own:3@s.whatsapp.net">
      <enc v="2" type="msg">...DSM ciphertext...</enc>
    </to>
  </participants>
  <device-identity>...</device-identity>
  <tctoken>...</tctoken>
</message>
```

The `device-identity` child is included when any target receives `pkmsg`.
Outgoing-message identity encoding includes the account signature key; the
pair-success acknowledgement uses its pairing-specific self-signed form.

Trusted-contact privacy tokens are optional. ExWapp accepts records from the
current seven-day bucket and the preceding three, stores them under known JID
aliases, keeps the newest copy, and drops expired values before sending.

Direct-message attributes do not include `phash`. The participant hash remains
useful for group topology and diagnostics.

## Participant hash

Version 2 participant hashes are derived as follows:

1. convert each device JID to `user.agent:device@server` form;
2. sort the resulting strings lexicographically;
3. concatenate them without a separator;
4. hash with SHA-256;
5. take the first six hash bytes;
6. encode with standard Base64 without padding;
7. prefix the result with `2:`.

The current device participates where the topology calculation requires it,
even though it is not an encryption target.

## Group fanout

Groups use one SenderKey encryption for the top-level `skmsg`. Devices that do
not yet have the group sender key receive a SenderKeyDistributionMessage through
their individual `pkmsg` or `msg` session.

```xml
<message id="3EB0..." type="text" to="group@g.us"
         addressing_mode="lid" phash="2:...">
  <enc v="2" type="skmsg">...group ciphertext...</enc>
  <participants>
    <to jid="member:0@lid">
      <enc v="2" type="pkmsg">...sender-key distribution...</enc>
    </to>
  </participants>
  <device-identity>...</device-identity>
</message>
```

Group participant targets must match `addressing_mode`. Unlike a direct
message, the top-level group content is not DSM-wrapped and `<participants>`
contains only sender-key distribution targets.

## Inbound routing and decryption

An inbound message can expose identities through `from`, `participant`,
`sender_lid`, `sender_pn`, `participant_lid`, or `participant_pn`. ExWapp:

1. extracts available identities;
2. adds device-preserving and device-stripped forms where appropriate;
3. expands them through PN/LID mappings;
4. collects root and nested `<enc>` payload candidates;
5. tries the payload-by-sender candidate matrix until one decrypts.

After decryption it removes padding, decodes the generated message protobuf,
processes sender-key distribution and protocol messages, unwraps DSM payloads,
persists relevant chat/session state, and publishes user content. Internal
protocol payloads do not become empty chat messages.

`pkmsg` routing first attempts a stored session matching the envelope base key.
Fresh X3DH creation is a fallback when no retained/current session matches.
For `state="false"`, both paths use a temporary session copy under the normal
mutation lock. Successful authentication consumes any one-time prekey without
saving a session or advancing existing ratchets and pending aliases. Failed
stateless decryption leaves established sessions intact.

## ACKs, receipts, and retry

### Protocol ACK

Inbound message, call, status, and notification stanzas are acknowledged at the
connection boundary before ordinary decryption, persistence, or publication.
This ACK uses the priority control queue. Required participant, recipient, and
type attributes are copied or derived from the stanza.

Protocol ACK is distinct from application delivery state. After successful
message processing, ExWapp sends the appropriate delivery receipt.

### Outbound ACK classification

An outgoing socket write is not acceptance or delivery. A later server ACK can
accept or reject the message. Only an ACK with `class="message"` updates its
stored status; other ACK classes may reuse the ID for unrelated operations.
`ExWapp.Error.Ack` currently classifies known ACK
codes conservatively:

| ACK code | Category | Runtime treatment |
| --- | --- | --- |
| `463` | Session | Refresh peer Signal state before bounded resend |
| `429` | Throttled | Retriable only after backoff |
| `479` | Transient | Retriable with backoff |
| `503`, `515` | Transient | Retry after reconnect |
| `401`, `403` | Permanent | Do not retry the message |
| `404`, `405` | Permanent | Recipient/route unavailable |
| Unknown | Unknown | Treat as non-retriable until identified |

This table is for message ACK classification. Connection-level failures use
their own state transitions and must not be inferred solely from this table.

A `463` repair finds the retained payload, drops the affected peer session,
re-runs discovery/session establishment, re-encrypts, and preserves the message
ID. Repair attempts and backoff are bounded by runtime configuration.

### Retry receipts

When decryption fails for a recoverable reason, ExWapp can request a fresh
delivery with a retry receipt. Lost or unavailable key material forces a fresh
key bundle rather than requesting byte-identical ciphertext that cannot decrypt.
Retry counters bound repeated requests.

When an inbound retry receipt asks ExWapp to resend an outgoing message, the
runtime locates the stored original, dispatches the resend under the same ID,
and acknowledges the retry receipt only after dispatch. If the worker dies
before dispatch, the unacknowledged receipt can be delivered again.

## Binary and protobuf pipeline

### Outbound

```text
typed ExWapp.Message
  -> generated message protobuf
  -> optional DSM or sender-key distribution payload
  -> Signal padding and encryption
  -> binary-node construction
  -> binary-node encoding
  -> Noise transport encryption
  -> 24-bit framed WebSocket payload
```

### Inbound

```text
WebSocket bytes
  -> frame splitting
  -> Noise authentication/decryption
  -> optional binary payload decompression
  -> binary-node decoding
  -> stanza routing and ACK
  -> Signal candidate decryption
  -> generated protobuf decoding
  -> projection, persistence, receipt, event
```

Raw ciphertext and key material must remain raw binary node content rather than
UTF-8 strings. Empty/nil attributes are omitted. The binary-node encoder and
decoder handle the supported tokenized JID forms.

### Generated protobuf boundary

All WhatsApp protobuf encode/decode uses the generated Protox modules under
`lib/ex_wapp/wa_proto/`. They are a checked-in snapshot produced by
`scripts/update_wa_protos.sh` and must not be edited manually.

Wire tests pin fields that have caused compatibility errors, including:

- `WAWebProtobufsE2E.Message.conversation`: field 1;
- `extendedTextMessage`: field 6;
- `protocolMessage`: field 12;
- `deviceSentMessage`: field 31;
- `DeviceSentMessage.destinationJID`: field 1;
- `DeviceSentMessage.message`: field 2;
- `DeviceSentMessage.phash`: field 3;
- `ContextInfo.isForwarded`: field 22;
- `WebMessageInfo.participant`: field 5.

Schema presence does not make a message type part of the supported public API.

## App state and history

App-state collection patches are authenticated before application. Collection
version, LTHash, and mutation MAC state advance together. A mismatch triggers
resynchronization rather than applying unauthenticated or out-of-sequence data.

Inline history synchronization can ingest contacts, chats, messages, privacy
tokens, PN/LID mappings, and call-log records. Blob-delivered chunks are downloaded
in background tasks, authenticated, decompressed, and ingested through the same
projection. Only chunks delivered by the phone are imported, so history is not
guaranteed to be complete.

## Call signalling and call log

ExWapp records call signalling metadata but does not implement VoIP media or
answering calls.

| Call child | Local interpretation |
| --- | --- |
| `offer`, `offer_notice` | Ringing |
| `accept` | Ongoing/accepted |
| `terminate` | Final state using duration, creator, and prior acceptance |
| `reject` | Rejected |
| Negotiation-only children | Acknowledged but not stored as call-log transitions |

The authoritative phone-side outcome can later arrive as an app-state
`CallLogRecord`. History sync can also carry those records when call-log history
was enabled during pairing. Records merge by call ID; a transient state does
not overwrite an existing final outcome.

The generated E2E message schema also contains `callLogMesssage` (the field name
has three consecutive `s` characters), but ExWapp does not currently consume
that payload.

## Maintainer checklist

### Identity and discovery

- Keep one PN/LID family in each direct-message stanza.
- Store mappings before session selection.
- Include recipient and own identity in message-context device discovery.
- Exclude the current device from encryption targets.

### Key material and sessions

- Persist and flush local prekeys before advertising them.
- Never reissue an advertised prekey ID with different material.
- Reuse compatible sessions during normal sends; clear them only during repair.
- Persist an inbound session before deleting its consumed one-time prekey.
- Serialize mutation of the same ratchet.

### Outbound nodes

- Send the original payload to recipient devices and DSM to own devices.
- Preserve message IDs through retry and repair.
- Include `device-identity` when any target receives `pkmsg`.
- Use group `addressing_mode` consistently.
- Do not add `phash` to direct-message attributes.

### Inbound control flow

- ACK protocol stanzas before slow processing.
- Keep protocol ACK separate from delivery/read receipts.
- Try the sender/payload candidate matrix before declaring decryption failure.
- Bound retry receipts and session repair.
- Do not turn internal protocol payloads into user messages.

See [protocol flow](protocol-flow.md) for sequencing,
[architecture](architecture.md) for ownership boundaries, and
[strengths and limitations](strengths-and-limitations.md) for operational risk.

### Interactive messages and group management

`ExWapp.send_poll/5` creates a poll and `ExWapp.send_poll_vote/5` accepts
option names or an empty list to clear a vote. The session looks up the
original poll in the chat store. Incoming votes carry authenticated choices in
`message.content.details.choices` when the original poll and sender identity
are available. Preserve the poll record across restarts. Its 32-byte message
secret is private. [Upstream poll format and vote derivation](https://github.com/tulir/whatsmeow/blob/f9f3b1a41006e943fb35f90a72958c2415ec9a9c/msgsecret.go)

Use `ExWapp.edit_message/5` and `ExWapp.revoke_message/4` for messages sent
by this account. A group administrator can supply the original sender as
`:participant` to revoke their message. Incoming changes are delivered as typed events referring to
the original message ID. `ExWapp.send_album/4` sends the album parent followed
by its image and video children. Each received child carries its parent ID in
`content.album_id`. If a child fails, the result identifies the parent and
the children already sent. Send a remaining image or video with
`album_id: parent_id` to continue the existing album.

`ExWapp.Groups` provides server-backed group creation, membership and role
updates, subject and description changes, announcement and editing permissions,
and leaving a group. Inspect individual participant results for server errors.
