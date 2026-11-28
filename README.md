macOS Mail Bulk Exporter

  • Allows you to export macOS Mail messages in bulk to a number of searchable output formats including PDF, DOCX, RTF, and HTML. 
  • This app overcomes the 100 message limit that macOS has for exported messages. 
  • It includes the ability to filter messages by date, sender, recipient, subject, contents, and mailbox name. 
  • Messages can be exported with or without embedded images and with or without attachments. Mailboxes can be exported with or without sub-folders.
  • Requirements: Python3, Xcode Command Line Tools, and an installed copy of Google Chrome, Chromium, Edge, Brave, or Arc browser. (Browser is used in headless mode to create PDFs)
  • This project was created by Jeff Hirsch using Claude.ai to first write the original Python script and then later to wrap that script in Swift code to make it a full fledged macOS application. The codebase has been audited by a human programmer who found no issues and noted that the entire process treats your mail as read-only and does not alter any of its files at all.

WHAT'S IN THIS FOLDER
  Sources/            SwiftUI app (window, mailbox tree, settings, progress)
  Resources/export_mail.py   the export engine (same as original script, plus GUI hooks)
  Resources/AppIcon.iconset  app icon (AppIcon.svg is the editable source)
  Info.plist          app metadata
  build_app.sh        builds "Mail Exporter.app" from the command line

BUILD (easiest: one command, no Xcode project needed)
  1. Open Terminal in this folder.
  2. Run:   ./build_app.sh
     (if it says permission denied:  chmod +x build_app.sh)
  3. The app appears at  build/Mail Exporter.app  -- drag it to Applications.

BUILD IN XCODE INSTEAD
  1. File > New > Project > macOS > App (SwiftUI). Name it "Mail Exporter".
  2. Delete the generated ContentView/App files; drag in everything from Sources/.
  3. Drag Resources/export_mail.py into the project; tick "Copy items" and make sure
     the target is ticked (Build Phases > Copy Bundle Resources must list it).
  4. Target > Signing & Capabilities: REMOVE "App Sandbox". The app must read
     ~/Library/Mail and run Python, which the sandbox forbids.
  5. Build Settings: set "Swift Language Version" to Swift 5, macOS Deployment Target 13.0+.
  6. Add the four "...UsageDescription" keys from Info.plist to the target's Info tab.
  7. Optional icon: in the asset catalog's AppIcon, drag in the PNGs from
     Resources/AppIcon.iconset (build_app.sh does this automatically).
  8. Product > Archive (or Run).

FIRST RUN
  1. Open System Settings > Privacy & Security > Full Disk Access, click +, add
     "Mail Exporter", and switch it on. Quit and reopen the app.
  2. If you see "One-time setup needed", click Install and follow Apple's prompts. That
     installs the free Command Line Tools, which provide Python 3.
  3. For PDF output, Google Chrome, Microsoft Edge, Brave or Chromium must be installed.
     Without one, choose Word or Rich Text.

USING IT
  1. Tick mailboxes on the left (nothing ticked = everything).
  2. Choose where to save, name the new folder, pick a file type.
  3. Optionally set dates and filters, then click Export Emails.
  When it finishes, the output folder opens in Finder.

FULL DISK ACCESS
  • This program requires Full Disk Access to run. You will be prompted to enable this if it isn't already on.

GATEKEEPER WARNING
  • This app is "ad-hoc signed" and will show a Gatekeeper warning on first launch. It will need to be de-quarantined to run the first time: 
  • Example: sudo xattr -r -d com.apple.quarantine /path/to/MyApp.app
