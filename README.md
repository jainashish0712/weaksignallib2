# WeakSignal.dylib

Inject into an iOS app (sideloaded, LiveContainer, TrollStore) so its network requests cope better with a weak mobile
signal, and see by how much in an on-screen HUD. iOS 14+; the HUD's numbers need iOS 15+.

## What it changes (only for requests made through `NSURLSession`)

1. **Fewer round trips**
   - Open connections are kept through a trip to the background, so they don't have to be set up again.
   - Requests try HTTP/3 (QUIC) on the first connection (`assumesHTTP3Capable`). This only helps where the server
     supports HTTP/3.
2. **Don't fail and start again**
   - Idle timeouts are at least 60 s.
   - Requests wait for the network instead of failing (`waitsForConnectivity`).
   - At most 2 HTTP/1.1 connections per host, so the request you're waiting for isn't starved.
3. **Send less, reuse more**
   - The shared cache is raised to at least 50 MB of memory and 500 MB of disk.
   - A GET that fails for want of network gets the cached copy, when there is one, instead of an error.
   - Compression: `NSURLSession` already asks for gzip/br by itself. The CI log's "NOTE Accept-Encoding" line shows
     what it sends.

## Instagram (its own network stack, Tigon)
Instagram sends almost everything through Meta's own C++ network stack, not `NSURLSession`. So
`WeakSignalInstagram.m` hooks Instagram's own classes, and only when they are present; in any other app it does
nothing. It doesn't use IGFormat; what matters is the Instagram version inside the IPA.

Every hook was checked against two Instagram builds: 445.0.0 (the IGFormat 2.6.0 IPA) and 453.0.0 (IGFormat 2.8.0).

| | 453 | 445 |
|---|---|---|
| Signal drops, request timing, config getters (28) | ✓ | ✓ |
| Total request timeout | `initWithSandboxProvider:…` | `initWithLogger:andSandboxProvider:…` |
| Prefetch queue halving | ✓ | class doesn't exist; covered by 445's own off-screen settings below |
| Config names overridden | 22 of 22 | 19 of 22 (the 3 queue-size ones are 453-only) |

Before hooking, each method's argument types are compared with the ones it was written for. A missing method is
logged as "not found" and a changed one as "skipped", and neither is called. Other Instagram versions get the same
protection.

- **Signal drops:** a brief cell → no connection → cell drop makes Tigon close all its connections, as if the
  network had switched. A drop that recovers within 3 s is now swallowed, so the connections survive it. A longer
  drop is passed on 3 s late.
- **Prefetch:** the media prefetch queue runs half as many requests at once, so what's on screen gets the bandwidth.
- **Total request timeout:** doubled, so slow requests aren't cut off and started again.
- **Measurement:** every request's timings come from Instagram's own request summary.
- **Meta's own bad-network settings (MobileConfig).** Instagram reads its settings through config getters keyed by
  a number. `FBMobileConfigStartupConfigs convertSpecifierToParamName:` turns that number back into a name, and
  WeakSignal overrides these:
  - **Tigon transport:**
    - don't close connections on a network switch, and reconnect at once;
    - packet pacing;
    - Copa congestion control. Copa and Cubic are the only two compiled in, and Cubic cuts its rate on every
      random loss;
    - receive and idle timeouts of at least 60 s.
  - **Retries:** wait for connectivity instead of retrying while the network is gone.
  - **On a poor network, what's on screen first:**
    - dynamic request queues;
    - off-screen requests capped at 1 (poor network) or 2 (moderate network);
    - grid prefetch skipped on slow networks;
    - images that scroll away are cancelled;
    - payload limits follow the bandwidth.
  - **Video:** on a bad network, the bandwidth estimate is scaled to at most 0.6, so playback picks a bitrate
    that starts fast and doesn't stall.
  - **Caches:** image and video-prefetch caches of at least 500 MB.

  Numbers whose default isn't known are set "at least" or "at most" relative to Instagram's own value. The HUD
  lists every setting Instagram actually read, as "Instagram's value→ours", plus how many names the lookup
  resolved. If that count is 0, the name lookup doesn't work on this build and none of these overrides apply.

These are set once at launch, so they follow the launch's A/B state.

The HUD adds an "Instagram (Tigon)" table with:
- request time and first byte, Without vs With;
- the number of signal drops absorbed;
- the original and changed timeout and prefetch values.

## The HUD
A pill ("WS −38%") sits over the app.
- Drag it anywhere. Tap it for the panel.
- **Three-finger double-tap** anywhere hides or shows it.

The panel compares requests made **without** and **with** the dylib, and shows the change:

| Row | What it measures |
|---|---|
| Request time | Median, start to last byte |
| First byte | Median time until the reply starts |
| Failed | % of requests that got a network error |
| New connections | % of requests that needed a fresh handshake |
| Saved by cache | Requests answered from the cache instead of an error |

- A % appears once each column has 20 requests.
- Only cellular requests are counted by default. Tap "Cellular only" to count every network, for example when
  testing over Wi-Fi with Network Link Conditioner.
- **A/B each launch** (on by default) alternates the dylib on and off each time the app starts, so both columns fill
  as you use the app normally. "Dylib: ON/OFF" sets it by hand instead, which turns A/B off.
- The figures are kept between launches. Reset clears them.
- The signal differs from one launch to the next, so treat the % as an indication.

## Limits
- **Apps with their own network code** are not affected: C++ sockets, Chrome's networking stack, many games, and
  probably Spotify's audio streaming.
- **Other request paths:**
  - Requests on `NSURLSession.sharedSession` get only the HTTP/3 and cached-copy parts.
  - The cached-copy fallback only covers requests with a completion block.
  - Whether Swift `async` requests go through these hooks is untested.
- **With no signal at all**, requests wait for the network rather than failing. The cached copy therefore mostly helps
  with timeouts and dropped connections.
- **The HUD's metrics come from a per-task delegate** (iOS 15+), which is only set when the app hasn't set its own. It
  passes the metrics on to the app.
- **Cancelled requests:** a request the app cancels before the cancellation is recorded may count as failed. This
  affects both columns equally.

## Build
GitHub Actions (`.github/workflows/build.yml`):
1. Runs `tests/WeakSignalTest.m` on macOS.
2. Builds the arm64/arm64e `WeakSignal.dylib`.
3. Uploads it.
