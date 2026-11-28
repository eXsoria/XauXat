# iOS WebRTC audio peer probe

Compare the ICE candidate buffer at `02794be9d6ccecccbc78d3074137e180d8fd66d4` with the buffer in your working tree. Each sample launches a fresh simulator process with two native WebRTC peers. One generates a 400 Hz tone, the other 1100 Hz. They exchange signaling in memory and send RTP to each other using locally gathered candidates. The ICE server list is empty. The probe needs no account, microphone, credentials, or external service.

## Run

Use a Mac with Xcode, Python 3, a dedicated booted iOS simulator, and the WebRTC M110.0.0 XCFramework resolved by the app. The Git checkout must contain the baseline commit. Set `WEBRTC_XCFRAMEWORK` to the existing framework directory and `SIMULATOR_UDID` to that simulator's identifier. From the repository root run

```sh
python3 scripts/ios/call-peer-probe/run.py \
  --framework "$WEBRTC_XCFRAMEWORK" \
  --device "$SIMULATOR_UDID" \
  --samples 3 \
  --output local-audio.json
```

The runner extracts the production buffer declarations, compiles the two temporary fixture apps, then installs, launches and removes each fixture in turn. `--repo` selects another checkout if needed.

## Read the results

The JSON contains one entry per sample under `baseline` and `corrected`. Both peers must receive RTP and produce decoded PCM with absolute amplitude above 500 for the sample to pass. The runner exits with an error if either revision fails.

| Field | Meaning |
| --- | --- |
| `offer_ms`, `answer_ms` | Time when each side's initial candidate batch was ready to accompany its SDP. |
| `initial_A`, `initial_B` | Candidates in each initial batch. |
| `ice_A_ms`, `ice_B_ms` | First connected or completed ICE state at each peer. |
| `decoded_A_ms`, `decoded_B_ms` | First playout callback at each peer with PCM above the threshold. |
| `packets_A`, `packets_B` | Inbound RTP packets observed when reading each peer's statistics. |

All times use the same monotonic clock, starting immediately before peer A creates its offer. A missing timestamp is recorded as `-1`. The amplitude check detects non-silent PCM and does not identify its frequency. These measurements cover local WebRTC negotiation and media. End-to-end XauXat calls also involve app signaling, Tor, CallKit, hardware audio routing and optional frame encryption.
