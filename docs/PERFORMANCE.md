# Performance notes

## Why the original capture path was slow

Repeatedly running `adb exec-out screencap -p` performs PNG compression on the
phone, transfers a complete image, decodes it on the Mac and starts a new ADB
process for every frame. On the Android device used during development this
measured about 1.49 FPS.

## Current Android pipeline

```text
SurfaceCapture -> MediaCodec H.264 -> persistent ADB tunnel
               -> scrcpy media framing -> VideoToolbox/AVSampleBufferDisplayLayer
```

The client uses the bundled scrcpy 4.0 server and requests:

- H.264 video
- maximum encoded dimension of 1280 pixels
- a 30 FPS ceiling
- an 8 Mbit/s bitrate ceiling
- no audio and no scrcpy control socket

The client parses scrcpy's session and media packet headers, sends complete
frames directly to `AVSampleBufferDisplayLayer`, marks samples for immediate
display and does not add a playback buffer.

## Real-device measurements

Development measurements on a Huawei OCE-AN10 over ADB Wi-Fi:

| Metric | Result |
|---|---:|
| Dynamic camera preview | approximately 27–30 FPS |
| Mac CPU average | 4.0% |
| Mac CPU P95 | 6.1% |
| Mac memory average | 90.3 MB |
| Input to next video frame | 17–115 ms |
| Automatic Wi-Fi reconnect | approximately 4 seconds |

Results depend on the phone encoder, Wi-Fi conditions, macOS hardware and the
content being displayed. Static Android surfaces may intentionally emit fewer
frames.
