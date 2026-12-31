## 0.1.0-rc.7

* **How often an error came:** an error thrown again and again is still sent once per session, and HintDot now shows
  how many times it came in each session. The count goes about once a minute, when the app leaves the front and at the session's
  end.

## 0.1.0-rc.6

* **Why Android closed the app:** on Android 11 and later the next launch reads the system's own reason. A session the
  app never closed now tells an "app not responding" (ANR), a crash, a lack of memory and a user who closed the app
  apart. No permission is needed, and no thread dump leaves the device.
* **Events go at once when the app comes back:** after a time in the background the first ones could wait for about 30
  seconds. A pause the server asked for still holds.
* **Freezes:** a freeze of 2 seconds or more the app came back from is reported with its length, on Android 11 and later
  and on iOS, and a session closed while the app was frozen says so. Not in a debug build.
* **Apple's privacy manifest is filled in:** `PrivacyInfo.xcprivacy` declares an install id, product interaction, crash
  and other diagnostic data, for analytics, linked to the user and not used for tracking. User feedback is not in it:
  an app that calls `sendFeedback` declares its text in its own manifest.
* **An idea category for feedback:** `HintDotFeedbackCategory.idea` beside `bug` and `other`.
* **The app's data deleted on HintDot starts the install again:** the SDK keeps the data epoch each answer names and
  sends it with every batch. A batch the server refuses as made for deleted data (HTTP 409, `DATA_EPOCH_CHANGED`)
  drops what was queued but the users' feedback messages, which go again (one written offline after the deletion is
  kept), ends the open session without a `session_end` and starts a new one at the next tick, event or return to the
  front, with `session_start`, `session_num` 1 and `first_launch`, under the same install id. Retention and the
  first-session funnel see the user again without a restart of the app.

## 0.1.0-rc.5

* **`app_update` says what changed:** a new property `changed` with the value `version` (a new version number) or `rebuild` (a new build of the same version).
* **The full version in every batch:** `flutter/0.1.0-rc.5`, so a session shows which release it ran.

## 0.1.0-rc.4

* **Events go to `/v1/events`**, not `/api/v1/events`. The endpoint stays `https://api.hintdot.com`, and the
  service still accepts the old path from earlier versions.
* **User feedback:** `HintDot.sendFeedback(text, category: HintDotFeedbackCategory.bug, props: ..., attachDetails:
  ...)` sends a message the user wrote in the app's own form, at once. With consent, or in anonymous mode, it belongs
  to the session, so the Feedback screen shows what the user did before it. Without consent it is still sent, as the
  message alone, held in memory and never written to disk. With `attachDetails` it carries the app's last log lines:
  what `debugPrint` printed, the errors the SDK saw and lines handed to `HintDot.addLogLine`, every absolute path cut
  to its file name and every URL without its query. At most 5 messages a minute.
* **Nothing before the user answers:** full mode no longer keeps events in memory until the consent answer. They
  are dropped, and a "yes" starts the install's first session at that moment, with `session_start` and
  `first_launch`.
* **No `debug` field in a batch:** the server keeps builds apart by key, one app per build kind, and never read
  it. Debug and profile builds still send every 2 seconds.

## 0.1.0-rc.3

Changes since rc.2:

* **Engaged time keeps the fractions of a millisecond** between the one-second ticks. Before, up to
  1 ms a second was dropped.

## 0.1.0-rc.2

Changes since rc.1:

* **A launch in the background is not a visit.** When iOS starts the app for a silent push or a
  background fetch, no session starts. The session and `first_launch` open the first time the app comes
  to the front, so Retention counts no false return and the background is not engaged time. Events
  tracked before that are sent then.
* **`heartbeat` carries `engaged_ms`**, the session's foreground time up to it. A user who never opens the
  app again leaves their last session without a `session_end`. Its foreground time is then known up to
  the last `heartbeat` that arrived. Time after it is not counted.
* **`flush()` is never lost:** a flush asked while a request is in flight is kept and sends right after
  the answer. Nothing is sent after the app quits.

## 0.1.0-rc.1

First release candidate.

* **Disk queue** with batches and backoff. A full queue (10 MB) drops ordinary events first and keeps
  `session_start` and `session_end`. A batch that cannot be read stays whole, and a file that cannot be
  deleted is never sent twice.
* **Sessions** from the app lifecycle with recovery of a lost end, and `heartbeat`.
* **Consent modes.** Full mode sends nothing until the user answers: before the answer the events are
  held in memory only. `setConsent(true)` sends them under the new install id in the same session, so
  a user who agrees is one user, not two. `setConsent(false)` drops them and stops collecting, on later
  launches too. At most 1000 events are held, plus every session start and end. Anonymous mode uses an
  id renewed each UTC week and is the developer's choice for the whole app, not a fallback after a
  refusal. An opt-out stops collecting.
* **Screens:** `screen_view` from `HintDotNavigatorObserver`, which follows the top route, so removing
  or reordering routes under it changes nothing.
* **`app_update`** with the previous version and build.
* **Errors:** Dart errors with stack frames parsed on the device.
* **Device facts** from the plugin's own Android and iOS code, with no third-party packages.
* **Warnings** for events the device or the server refused, so a typo shows in the console.
