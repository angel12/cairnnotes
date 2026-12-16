# Live handwritten notes

Private vault previews and coediting · December 2026

**Two explicit modes.** Ordinary Edit can send temporary, single-writer previews. Only Save changes the vault in that mode. [Draw together](handwritten-notes.md#draw-together) is a separate action that commits pen and marker additions to encrypted vault history. Turning on previews alone never starts automatic drawing saves.

**First demo.** Open a synced drawing on an iPad and a Mac. Write a sentence on the iPad, erase part of a stroke and undo the erasure. The Mac shows each change without reopening the drawing. Save and verify the Mac shows the saved result once, with its page and zoom intact. Repeat with Discard and verify that both saved files stay unchanged.

## Milestone 1 · Local replay and size measurements

[InkSession](../apps/apple/Ink/InkSession.swift) offers an explicit in-memory preview channel for clean, unrecovered sessions. The editor attaches it when the private connection has automatic sync and live drawing previews enabled.

[InkPreview](../apps/apple/Ink/InkPreview.swift) compares accepted document revisions on a background task. For each changed page it keeps the matching prefix and suffix and replaces the intervening strokes in one operation. This preserves layer order and exact samples, including split erasures. Widely separated edits can include unchanged strokes between them. The receiver checks removed IDs and validates the candidate before replacing its projection. Changes to pages, boxes or pins end the stream.

Both queues hold at most 16 entries. Input overflow ends the session to avoid skipping unsupported edits. A slow receiver can miss frames and must wait for a cumulative update. The sender emits one at startup and after a configurable number of changes. The publisher refreshes after 128 changes and sends a heartbeat every three seconds.

**Gesture boundary.** [Mac](../apps/apple/Ink/MacInkCanvas.swift) submits edits at drag end. On [iPad and iPhone](../apps/apple/Ink/InkCanvas.swift), drawing changes and gesture completion arrive separately. Use gesture state only to delay publication until capture settles. Derive content from the validated document. Check multiple callbacks, cancellation, late capture after pen lift and rejected edits on hardware.

### Measurements

Run [InkPreviewTests](../tests/apple/InkPreviewTests.swift) in the MacTests or MobileTests target and filter the console for `INK_SIZE`. The test simulates two strokes per second for ten minutes using PencilKit pen and marker samples with deterministic position and pressure variations. It then splits 20 strokes in one gesture. These are synthetic sizes, not network or physical Pencil latency measurements.

| Mac debug run, bytes | JSON | zlib | Padded, sealed and base64 encoded |
| --- | ---: | ---: | ---: |
| Median gesture | 9,476 | 2,899 | 4,136 |
| 95th percentile gesture | 15,208 | 4,506 | 6,184 |
| Largest gesture (split erase) | 96,696 | 15,585 | 20,860 |
| Cumulative after 1 minute | 1,063,998 | 177,562 | 236,924 |
| Cumulative after 5 minutes | 5,558,098 | 925,589 | 1,234,300 |
| Cumulative after 10 minutes | 11,184,395 | 1,861,438 | 2,482,216 |

The harness pads compressed frames to a multiple of 256 bytes, seals with AES-GCM and measures base64 bytes excluding transport framing. The iPad simulator also crossed 1 MiB by five minutes. The relay therefore accepts multipart uploads. Measure the cost of repeated refreshes on physical hardware before tuning the cadence.

## Milestone 2 · Paired viewing

### Consent and access

[Setup and usage](handwritten-notes.md#live-drawing-previews) cover the separate opt-in on each device. [InkRelay](../apps/apple/Ink/InkRelay.swift) requires an authenticated [liveBase](../apps/apple/SyncVault.swift) and matching saved digest. New drawings must sync first. Reference panes and recovered drafts are excluded. Managed folders remain disabled because a shared key cannot prove which member authored a stroke.

### Temporary relay

[The server](../server/src/ink.rs) uses a dedicated `/v1/shares/{share}/live/{room}/ink` route. Every read and write checks the current grant. A viewer only reads. Each writer session is bound to the credential that created it. Preview payloads never enter Markdown append, SQLite or backup history. Normal access accounting still applies.

- Room IDs and payload keys derive from the private share key, share ID, snapshot, file UUID and base digest under `cairn/ink-preview/v1`. Each frame contains its session, sequence and payload type. The client compresses JSON, pads to a 256-byte boundary, then seals it with AES-GCM and a fresh nonce. The relay sees an opaque room, session, frame timing, sequence, type and sizes.
- The client splits the sealed base64 data into uploads of at most 1 MiB. The relay publishes only after the ordered parts arrive. The client verifies the complete authentication tag before bounded decompression (24 MiB maximum) and document validation. Missing or reordered bytes cannot produce a partial drawing.
- The relay retains a cumulative update and subsequent changes, up to 256 frames, 4 MiB per room and 64 MiB globally by default. Set `CAIRN_INK_PREVIEW_BYTES` to adjust the global encoded payload budget. Oversize deltas trigger a cumulative refresh. If that cannot fit, the writer pauses sharing and keeps editing locally.
- [WebSocket notifications](../server/src/socket.rs) wake a reader to fetch changes. An active socket rechecks every two seconds. HTTP polling falls back to roughly 350 ms. The relay expires idle sessions after ten seconds. Discard leaves a temporary empty record so a delayed upload cannot immediately recreate the preview.

### Reader and session lifecycle

[InkReader](../apps/apple/Ink/InkReader.swift) renders a separate projection in the foreground. Export, recognition, links and editing use the saved document. Reloading the same page after automatic sync retains its viewport. Both the full image and magnified crop track the display revision.

| Event | Behavior |
| --- | --- |
| Save to the original path | Send the saved digest and trigger normal sync after closing. Show “Waiting for saved drawing” for at most ten seconds. Switch to the matching saved file on arrival, or show the local saved version on timeout. |
| Discard, Keep Draft, save to a recovered path, background, disable previews or lose access | Cancel queued sends, clear local preview state and attempt an end message when authorized. Readers expire idle sessions after ten seconds even if the end message is lost. |
| Reader enters Edit, navigates away or changes its installed snapshot | Clear the preview before loading the saved version. Recheck eligibility before joining again. |
| Two active writer sessions in the same room | Pause viewing while both are live. Resume only from a fresh cumulative update after one ends or expires. Both can continue locally. |

### Verification

Run `cargo test -p cairn-server` for authorization, revocation, partial uploads, competing sessions, expiration and delayed writes after Discard. Run `scripts/roundtrip.sh <simulator-UDID>` for the Apple suites. [InkRelayTests](../tests/apple/InkRelayTests.swift) uses two client instances on each platform against a disposable server. It checks snapshot isolation, tampering, a large multipart transfer, WebSocket and HTTP reads, an erasure, the save marker and cleanup. A separate exchange sends edited sample drawings between the Mac and iPad test hosts, compares the complete documents and renders the received ink through PencilKit.

### Remaining release checks

- Extend [InkVaultTests](../tests/apple/InkVaultTests.swift) and [SeamlessSyncTests](../tests/apple/SeamlessSyncTests.swift) for delayed Save, Discard, interrupted sync, external move or deletion, revocation, old servers and changed snapshots. Keep [offline merge and recovered copies](../apps/apple/SyncPlan.swift) unchanged.
- Test relay restart, eviction, viewer write rejection and writer revocation during an open socket. Verify no preview rows enter `live_ops_v1` and no preview payload appears in backups, logs or client caches. Normal access accounting may change.
- On physical devices, target p95 under 500 ms from pen lift to remote paint on local Wi-Fi. Record notification, pull and render latency separately. Compare polling, memory, dropped frames and local input latency with previews off. Test zoomed erasure while a previous crop is rendering.

## Milestone 3 · Draw together

[InkSession](../apps/apple/Ink/InkSession.swift) runs a foreground exchange roughly 450 ms after each previous pass completes. Before publishing, it checkpoints the exact revision on the serial draft queue. While waiting for the network the editor can continue collecting strokes. Incoming changes wait for the Pencil or pointer to finish. The editor reapplies any newer local contributions before refreshing the canvas. Before replacing the file, the checkpoint queue reapplies pending edits to the incoming drawing and stages the result with both file digests. Recovery recognizes either side of an interrupted replacement. An unrelated file still triggers conflict recovery. Both startup and read-only index rebuilds resolve the draft against the current file without changing the stored digests. Undo and redo during an exchange are serialized with the file replacement before the canvas changes. A clean acknowledgement removes the checkpoint.

If writing the drawing or its sync baseline fails after publication, the open editor retries the local installation using the accepted revision. It checks access, history, the baseline and the exact file contents again. It skips an already completed file replacement and stops on an unrelated edit. Closing the editor ends this retry loop. Ordinary sync and draft recovery remain available after reopening.

Done pauses the foreground loop while the editor drains pending exchanges. If closing fails, Continue drawing resumes automatic exchange in the same scene. Keep local draft and close waits for the current exchange and flushes remaining edits without starting another upload.

[InkContributions](../apps/apple/Ink/InkCollaboration.swift) tracks groups of additions to existing pages. The latest accepted snapshot establishes layer order. Each writer adds missing IDs at the end of the target page, skips exact duplicates and rejects mismatched ID reuse. Undo removes the exact strokes in the last local group. Redo appends them again. Other people's changes never enter this stack. Infinite canvas growth combines the outermost edges from both devices while preserving absolute stroke coordinates. General editing remains available through ordinary Edit after leaving the session.

[VaultSync](../apps/apple/SyncVault.swift) requires a private editor grant, an installed drawing matching the disk bytes and a compatible snapshot chain. [SyncArchive](../apps/apple/SyncArchive.swift) reuses the encrypted file chunks and conditional manifest publication already used by vault sync. It changes only the drawing entry and marks the snapshot with the drawing UUID inside the encrypted payload. A competing publication causes a retry from the new head. Replaying the same stroke IDs after a lost acknowledgement cannot duplicate the marks. A restore or ordinary snapshot ends the chain. The client verifies that all other manifest entries are unchanged before advancing its installed baseline. Local replacement checks the expected bytes.

This design keeps committed drawings available to ordinary sync, backup and restore without a separate durable drawing log. Each batch creates a snapshot and can rewrite many chunks of a large file. The poll interval excludes network and encoding time. End-to-end latency and storage growth on physical devices remain unmeasured.

[InkTogetherTests](../tests/apple/InkTogetherTests.swift) runs under the paired roundtrip script with a separate disposable share. It checks convergence, a stroke arriving during integration, per-writer undo and redo, layer order, unrelated local edits, clean checkpoints and rejection of external disk changes.

## Milestone 4 · Live movement and participants

[InkPresence](../apps/apple/Ink/InkPresence.swift) runs only while a Draw together editor is active. Each open editor generates a random peer ID and publishes an encrypted name, page ID, sequence, tool state and up to 96 rounded page coordinates. The client coalesces input between exchanges, waits 50 ms after each pass and sends an idle heartbeat every two seconds. Long gestures are progressively simplified. Every packet replaces the trace, so a missed packet heals on the next update. The full-fidelity stroke still comes from the saved drawing.

The [relay](../server/src/live.rs) holds the latest presence packet per peer in memory for ten seconds. A separate room and AES-GCM key derive from the private share key, drawing UUID and `cairn/ink-presence/v1` context. This keeps a session connected across drawing commits. The client uses WebSocket presence and pull commands with HTTP fallback. An observer can correlate activity within the room and see timing and sizes. The shared key authenticates membership only. A participant can choose any display name.

The canvas displays a noninteractive overlay in page coordinates. Mac uses the paper scale. iOS uses the PencilKit zoom and content offset. Pen lift clears the temporary path and leaves a short-lived pointer. Receivers ignore their own packets and stale sequences for active peers, hide stalled pointers after two seconds and expire participants after ten seconds without a new sequence. Connectivity problems in this channel leave ordinary drawing exchange independent.

[Paired tests](../tests/apple/InkTogetherTests.swift) exchange an in-progress marker position before either host commits a stroke and check the file bytes. Local tests cover long gestures, tampering, cross-file isolation, invalid coordinates, gaps, duplicates, page switching, pen lift and expiry. Physical Apple Pencil hover, zoom alignment and motion-to-display latency still need a hardware pass.
