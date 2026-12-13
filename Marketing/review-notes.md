# App Review notes

1. Screen recording: see attachment. Flow: launch → main features → Settings → quit.
2. Purpose and audience: Comic Viewer is a reader for comic files the user already owns (CBZ, CBR, PDF, folders of images). It is for comic readers on the Mac. It shows comics page by page or panel by panel, and keeps a library of the user's comic folders with covers and reading progress.
3. Setup and access: no account or login. Launch the app and choose File > Open to open any CBZ, CBR or PDF comic, or File > Add Folder to Library to add a folder of comics to the library. View > Panel by Panel steps through panels; View > Edit Panels opens the panel editor.
4. External services: none are required, and the developer runs no servers. Two optional ones, both under the user's control:
   - iCloud Drive (Apple): the app's own iCloud folder holds comics the user puts there, plus small files with reading positions and panel edits, so they follow the user to their other devices.
   - Anthropic API (third-party AI), bring your own key: in Settings a user may enter an API key from their own Anthropic account. The panel editor's Ask Claude button is disabled until they do. Pressing it shows a one-time consent dialog that names Anthropic and what is sent, then sends an image of the page on screen to api.anthropic.com with the user's key and receives panel rectangles. Nothing is sent without that press. The app ships with no key, sells no access and has no in-app purchases; Anthropic bills the user's own account. The developer receives no data. No analytics or payments.
5. Regional differences: none. Identical functionality in all regions; English only.
6. Regulated industry / third-party material: not applicable. All code and artwork are original. The app contains no comics; users open their own files.
