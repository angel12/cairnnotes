# QR pairing

A QR code is another way to move a pairing or invitation code between devices. It carries the same credentials as the text code and nothing else. Treat it exactly like the code.

## Show a code

After creating an invitation in **Members and invitations**, Cairn shows it as a QR code beside **Share invitation**. Hold it up to the other device. The QR code disappears with the text code when you choose **Hide code** or leave the screen.

To display a private pairing code, paste it into the new connection field and expand **Show pairing QR code**. Use a separate device credential for the recipient.

Anyone who photographs or screenshots the QR code gains the same access as someone who receives the text code. An invitation can still be claimed only once, within 24 hours. A code from **Pair another device** must be used within 24 hours, but stays valid for anyone who holds it once used. Owner and private pairing codes are reusable, so show those only to your own devices.

## Import a code

On the receiving device, open **Private sync** and choose **Add connection** if already paired. Then use one of these.

- **Scan QR code** (iPhone and iPad) opens the camera. Cairn asks for camera access the first time. The scanner closes as soon as it reads a valid Cairn code.
- **Import QR code from file…** reads a screenshot or photo from Files or Finder.
- **Import QR code from Photos…** reads an image from the photo library. Cairn receives only the image you pick and needs no photo library permission.

The code lands in the same field as a pasted code. Choose the folder, preview and apply as usual. A QR code that is not a valid Cairn code is rejected with a message and the field is left unchanged.

Scan with Cairn. Other readers may offer to search the web for the contents or keep them in a scan history.

## What is in the QR code

The payload is `cairn-pair:` followed by the unchanged base64 pairing code. Cairn also accepts a QR code holding the bare code. The prefix marks the contents as an app link instead of plain text, which is intended to stop generic scanners from offering a web search for your credentials. Cairn does not register the scheme, so tapping such a link does nothing.

Cairn validates the code before drawing a QR code and after reading one, with the same rules as the text field. The server must use HTTPS or the local test address, and the share ID, token and key must have the expected sizes.

## Privacy

- Encoding and decoding happen on the device with Core Image and Vision. Nothing is sent to the sync server or any other service.
- The QR image exists only in memory. Cairn does not write it to disk, the clipboard or the photo library.
- Imported images are read into memory, scanned and discarded. Images over 50 MB are refused.
- Camera frames stay in the system scanner. Cairn receives only the decoded text.
- The QR view is marked privacy sensitive, so the system redacts it where it redacts other private content. This does not block screenshots or screen recording.

Delete screenshots of a pairing QR code after use. If one leaks, revoke that member in **Members and invitations**. For a private share, revoke a device from **Pair another device** with **Revoke** in the web console or `admin access revoke --db`, and an administrator-issued device token with `deploy/pair.py revoke`.

## For developers

`apps/apple/PairingQR.swift` holds everything.

- `PairingQR(code:)` shows a code. It displays an error instead of a QR code when the code is invalid.
- `PairingQRImport(code:)` writes a scanned code into a `Binding<String>`. Place it in a `Form` section next to the code field. It contributes one row per action.
- `PairingQRCode` has the pure functions for the payload, image rendering and image scanning. `tests/apple/PairingQRTests.swift` covers them.

The camera row appears only on iOS devices that support the system scanner and only when the app declares `NSCameraUsageDescription`. Without that key the row stays hidden, because requesting the camera would terminate the app. File and Photos import need no extra permissions or entitlements.
