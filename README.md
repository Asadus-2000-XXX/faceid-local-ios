# FaceID Local for iPhone

SwiftUI and AVFoundation on iOS 17 or newer. Local YuNet detection, SFace identity matching and PAD use pinned OpenCV models. The application requests camera access. Gallery metadata, vectors and five enrollment JPEGs are encrypted with a device-only key and reside outside Documents.

Choose the front TrueDepth sensor or a supported rear LiDAR sensor for depth. RGB is available on the ordinary rear camera. The active sensor supplies RGB and synchronized depth in the available hardware format. GLB export uses calibrated pinhole unprojection of the visible face and embeds the corresponding JPEG. Unseen areas and the back of the head are outside the captured surface. Fine export interpolates measured neighboring depth and may exceed one million triangles. Interpolation adds geometry density, without adding measurements. An export requires the operator to confirm consent and intentionally becomes visible in Documents for file sharing.

The manual GitHub Actions workflow creates a device arm64 unsigned IPA, validates its assets and a synthetic GLB, and attaches the IPA and checksum. For Windows installation, re-sign the IPA with the user's Apple account on the Windows PC. USB file transfer uses Apple Devices → Files → FaceID Local. Apple credentials and real app data are outside the CI build.
