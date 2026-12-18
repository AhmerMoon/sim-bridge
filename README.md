<p align="center">
  <img src="assets/images/logo.png" alt="Sim Bridge logo" width="96" />
</p>

# Sim Bridge

**An Android-to-iPhone SMS and call-alert bridge, built to solve a personal problem.**

My SIM was in an Android phone, while my everyday phone was an iPhone. I wanted to read incoming messages and call alerts without carrying both phones. Later, I added SMS sending so I could request a fuel-relief token from a shortcode directly from my iPhone.

Sim Bridge connects an Android Flutter app to an iPhone Home Screen progressive web app through Firebase and a Node.js API on Vercel. The Android phone keeps the physical SIM and sends SMS through its carrier; the iPhone provides the inbox and controls.

**Status:** working personal prototype, tested with a Realme Android phone and a physical iPhone. The current backend is restricted to one configured owner. This is not yet a multi-user commercial service.

## Download the Android APK

Get **sim-bridge.apk** from the [latest release](https://github.com/AhmerMoon/sim-bridge/releases/latest). `SHA256SUMS.txt` is provided alongside it to verify the download. The APK uses the owner's existing backend; downloading it does not grant access or enable public registration.

Every successful push to `main` runs the checks, builds a signed, non-debuggable release-mode APK, and publishes a numbered GitHub Release. The APK is also available as an Actions artifact. Release build numbers increase with the workflow run number. Manual builds can be started using **Actions > Project checks > Run workflow**.

CI restores the existing prototype signing identity from private GitHub Actions secrets so updates remain compatible with existing installations. This is a development certificate, not a Play Store release identity. A future production launch needs a deliberate signing migration. Do not uninstall a working installation just to update it.

### Android permission and installation warnings

This app genuinely needs sensitive permissions for its core functions:

| Permission | Purpose |
| --- | --- |
| Receive SMS | Capture new incoming messages |
| Read SMS | Recover messages missed by the receiver |
| Send SMS | Send the user's explicit request through the selected SIM |
| Read phone state | Identify active SIMs and incoming call state |
| Read call log | Recover completed calls and determine their outcome/duration |
| Read contacts | Optional contact-name lookup |

Google Play Protect can block internet-downloaded apps that declare sensitive SMS permissions. A valid signature or a release build does **not** guarantee removal of this block. See [Google's developer guidance and appeal process](https://developers.google.com/android/play-protect/warning-dev-guidance). The APK does not disguise or remove permissions needed by the bridge.

## What it does

- Forwards supported incoming SMS with sender, contact name and receiving SIM information. Verification codes and credential-like messages currently use a generic protected alert.
- Sends SMS from numeric conversations, including shortcodes, using an explicitly selected Android SIM. Carrier charges still apply.
- Supports incoming SMS from both SIMs, with separate SIM selection for call forwarding.
- Tracks ringing, answered, missed and declined cellular-call events, with call-log recovery when Android events are missed.
- Delivers Web Push notifications to an installed iPhone PWA, including while the PWA is closed, subject to iOS notification and network behavior.
- Updates an open conversation through Firestore listeners without requiring a manual refresh.
- Saves message and call history locally, opens saved history offline, and synchronizes new or changed records on reconnect.
- Tracks unread state and uses the web app badge where supported.
- Uses persistent Android work, retry handling and delivery receipts to recover interrupted synchronization.

## How it works

```mermaid
flowchart LR
    SIM[Physical SIM] --> Android[Android Flutter app]
    Android -->|SMS and call events| API[Node.js API on Vercel]
    API --> DB[(Firebase Firestore)]
    DB -->|Live updates| PWA[iPhone Home Screen PWA]
    API -->|Web Push| PWA
    PWA --> Local[(Local offline history)]
    PWA -->|Send SMS request| API
    API -->|FCM wake-up and durable outbox| Android
    Android -->|Send through selected SIM| SIM
```

Firebase Authentication identifies the owner. Device credentials authorize Android uploads, and Firestore rules restrict direct reads. Server credentials stay in deployment environment variables. Local web history is stored in IndexedDB; native history and session storage use Flutter secure storage.

## Engineering decisions

**Duplicate prevention:** incoming events use stable identifiers, notification dispatch uses transactional claims, and an outgoing request retains its ID across retries. Android records dispatch state so an uncertain result does not automatically resend a potentially delivered SMS.

**Offline recovery:** the PWA caches its application shell and history. It performs an initial history sync, then reads changes using server update timestamps and paginated cursors. The service worker also saves complete pushed event rows for a later app launch.

**Android reliability:** phone-state monitoring is backed by call-log observation and periodic history recovery. SIM filtering remains active during recovery so an event is not forwarded from an unintended SIM.

**A real bug that shaped the design:** an answered call was missing after the iPhone had been offline. Investigation found that Android call forwarding was set to the other SIM; final answered-call notifications also needed support. The fix combined corrected SIM selection, terminal-call alerts, call-log recovery and persistent offline history.

## Stack

| Area | Technology |
| --- | --- |
| Android application and web interface | Flutter / Dart |
| Android event capture and SMS dispatch | Kotlin, Android telephony APIs |
| Persistent Android background work | WorkManager |
| Authentication and event storage | Firebase Authentication, Cloud Firestore |
| Android wake-ups | Firebase Cloud Messaging |
| Backend | Node.js, Firebase Admin SDK, Vercel |
| iPhone notifications and offline shell | Web Push, service worker, Cache Storage |
| Local web history | IndexedDB |

## Repository map

- `lib/`: Flutter interface, conversations, call history, authentication and local cache.
- `android/app/src/main/kotlin/com/example/sim_bridge/`: native SIM handling, event capture, recovery and outgoing SMS.
- `api/`: authenticated API entry points.
- `server/`: event storage, notification dispatch, outgoing queue and live-session tokens.
- `web/`: PWA manifest, notification worker, offline shell and Firestore listener integration.
- `test/`: Flutter unit and widget tests.
- `firestore.rules`: owner-scoped access rules.

## Run your own instance

The checked-in Firebase client identifiers are public application configuration, not server credentials. They point to the author's restricted personal deployment. **Create your own Firebase project and owner account to run an independent instance.**

Requirements: Flutter 3.38.3 / Dart 3.10, Android SDK, Java 17 and Node.js 24. iPhone notification testing requires a compatible iOS version, a Home Screen installation and notification permission.

1. Enable Firebase email/password authentication, Cloud Firestore and Firebase Cloud Messaging in your own project.
2. Replace the deployment-specific Firebase project IDs, public client keys and owner UID in `api/firebase-bridge.js`, `server/live-session.js`, `lib/main.dart`, `firestore.rules` and `android/app/src/main/res/values/firebase.xml`. The Firebase issuer, audience and FCM URLs in the API must match your project.
3. Configure the following **server-side** environment variables in your deployment:

   | Variable | Purpose |
   | --- | --- |
   | `FIREBASE_OWNER_UID` | Authorized owner account UID |
   | `FIREBASE_SERVICE_ACCOUNT_JSON` | Firebase service-account JSON with the required Firestore and FCM access |
   | `VAPID_PUBLIC_KEY` | Public Web Push application key |
   | `VAPID_PRIVATE_KEY` | Private Web Push signing key |
   | `VAPID_SUBJECT` | Web Push contact, such as a `mailto:` address |

4. Deploy your Firestore rules and the Vercel project. `vercel.json` builds the Flutter web app and generates the offline asset manifest.
5. Build the Android app with your own HTTPS deployment URL:

   ```sh
   flutter pub get
   npm ci
   flutter build apk --debug --dart-define=BRIDGE_URL=https://your-deployment.example
   ```

6. Add the website to the iPhone Home Screen, sign in and enable notifications. Sign in on Android, grant the required permissions, choose the intended call SIM and enable forwarding. Allow background activity where your Android manufacturer requires it.
7. Test notification delivery and SMS dispatch on your own devices. Leave the PWA online until Settings shows **Ready offline** before testing a cold offline launch.

Never commit service-account files, private VAPID keys, signing keys, device credentials or real message exports. Personal SMS/call captures and private credentials are excluded from Git. APK binaries are published as Release assets rather than committed to source.

For your own fork's automated APK builds, set `ANDROID_KEYSTORE_BASE64`, `ANDROID_STORE_PASSWORD`, `ANDROID_KEY_ALIAS` and `ANDROID_KEY_PASSWORD` as private Actions secrets, and change the release job's `BRIDGE_URL` to your deployment. Keep a secure backup of your signing key. Local release builds can use the same signing setup through `ANDROID_KEYSTORE_PATH` and the other three environment variables.

## Verification

```sh
flutter analyze --no-pub
flutter test --no-pub
node --check api/firebase-bridge.js
node --check server/bridge-events.js
node --check server/sms-outbox.js
node --check web/push-worker.js
node --check web/firebase-live.js
```

The committed Flutter suite covers session restoration, account-specific local history, read state, conversation updates, SMS retries, SIM selection and stale-response handling. GitHub Actions runs static analysis, Flutter tests and JavaScript syntax checks.

Additional local validation used a Firestore emulator and browser automation to exercise paginated sync, live replies, offline cold launches, reconnect recovery and notification receipts. Those machine-local harnesses are not part of this repository. Physical iPhone/Android testing remains necessary for OS background behavior and carrier SMS delivery.

## Current limitations

- One configured owner; account isolation for multiple customers, subscription management and commercial onboarding are future work.
- The Android phone must be powered on, connected to the internet and able to use its SIM to send SMS. A locked screen is supported; a powered-off phone cannot send.
- Call alerts and history are supported. Answering or declining the cellular call from the iPhone, live audio forwarding and native iOS CallKit presentation are not implemented.
- This PWA does not inject messages into Apple's Messages app or provide another app with native SMS autofill.
- iOS Focus settings, notification permissions, connectivity, Android force-stop and manufacturer battery restrictions can delay or prevent delivery. This is not an emergency-call service.
- Firebase and hosting quotas apply. Commercial use also requires a hosting plan that permits it.
- Android package identifiers and the signing identity still use prototype defaults. GitHub APKs run in release mode, but are not Play Store production releases; the documented debug command is for local development.

## Author

[Ahmer Moon](https://github.com/AhmerMoon)

Published for portfolio review. No open-source license has been granted. The bundled DM Sans font retains its license in `assets/fonts/OFL-DMSans.txt`.
