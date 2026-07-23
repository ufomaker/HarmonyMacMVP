# Security policy

## Reporting a vulnerability

Please use GitHub's private vulnerability reporting feature for this
repository. Avoid posting device identifiers, private IP addresses, pairing
codes or debugging logs containing personal data in a public issue.

## Security scope

This repository is an early-stage local-device collaboration prototype.

- Android control uses ADB debugging authorization.
- HarmonyOS control may use HDC debugging authorization.
- The HarmonyOS video/file protocol currently runs on the local network
  without TLS or an application-level pairing code.
- Protected, banking, password and DRM surfaces may be hidden by the operating
  system and should remain protected.

Use the project only on devices and networks you trust. Disable wireless
debugging when it is no longer needed.
