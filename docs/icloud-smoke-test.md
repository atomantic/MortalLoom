# Two-device iCloud release smoke test

Run manually before release. Pull request CI uses local fixtures and cannot verify real iCloud delivery.

## Prepare

- Use matching signed builds on a test iPhone and Mac in the same iCloud environment. Start with clean app sandboxes, iCloud Drive enabled and an empty test Apple Account **A** on both devices. Reserve another empty test account **B** for the isolation check.
- Use a disposable Mac login. Never switch personal accounts. Decline Apple Health access and use fictional answers. Omit `-sample-data` and `-fresh-start` because both bypass iCloud.
- Store exports privately outside iCloud Drive. **Import JSON** and **Restore from File…** replace the active store. Stop if unexpected data appears.

Time automatic delivery from save or reconnect until the other device reflects the change. If stalled, record the delay before trying **Settings → iCloud Sync → Sync with iCloud** (cloud arrows) or **Check Again** on the waiting screen. A locally verified revision alone cannot confirm delivery.

## Run in order

After each transfer, compare **Goals**, **Reflections** and fresh JSON exports on both devices. Check expected counts, titles, notes, stable IDs, one original reflection and both markers once added. Ignore JSON key order.

- [ ] **First upload.** With the Mac app closed, finish iPhone setup with North Star `QA Star` and first reflection `QA Seed`. Open the Mac app. Verify both arrived without repeating setup.
- [ ] **Unknown fields.** On Mac use **Settings → Data Export → Save Export…**. In a copy add `"qaRun": "release"` at the root and `"qaTag": "star"` inside the sole goal. Keep the ID and check-in. Use **Settings → Data Import → Import JSON** on the copy. Confirm both markers in the phone export.
- [ ] **Offline save.** Disconnect phone Wi-Fi and cellular. Under **Goals**, select the North Star, change **Notes** to `QA Offline` and save. Check locally, reconnect and verify the Mac receives the note without another edit. If refused, verify the draft remains, reconnect and retry. Mark offline delivery blocked in that case.
- [ ] **Foreground catch-up.** Background the phone. Add a standard goal `QA Mac` via **Goals → +** on Mac. Foreground the phone. Expect one new goal without relaunching.
- [ ] **Disjoint edits.** Open the North Star editor on both devices. Enter notes `QA Merge` on Mac. Keep the draft open. Rename the goal `QA Shared` on the phone and save. Allow time for delivery, then save the Mac draft. Expect both changes together.
- [ ] **Same-field conflict.** Repeat with two titles. Save `QA Phone` on the phone first. Allow delivery, then try saving `QA Conflict` on Mac. A silent overwrite fails. If refused, verify the draft remains, cancel and confirm `QA Phone`. If recovery opens, inspect **Browse Recovery Copies…** and choose **Use Current iCloud Copy…** only if the reviewed copy matches the phone. Stop if unresolved.
- [ ] **Edits on both devices while one is offline.** Verify both devices show the same revision, note which copies **Settings → Browse iCloud Recovery Copies…** already lists on the phone, then disconnect the phone. On the phone save two edits, one at a time: add a standard goal `QA Phone Offline`, then change the North Star **Notes**. On Mac add `QA Mac Online` and allow it to upload. Reconnect the phone and open MortalLoom there. Expect every edit on both devices with no recovery screen. Until the phone finishes, the Mac may ask you to open MortalLoom on the other device. An edit saved on the Mac during that time must also arrive. Then check **Settings → Browse iCloud Recovery Copies…** on the phone for new archived copies of both versions from this run. If there are none, iCloud never made a file conflict: mark this check inconclusive, not passed.
- [ ] **Overlapping edits while one is offline.** Repeat, but rename the same goal differently on each device. If no conflict is reported, mark the check inconclusive. Expect **Can’t open your data** on the phone with a message that two devices made changes. Verify **Browse Recovery Copies…** lists both versions. Choose **Use Current iCloud Copy…** and confirm both devices settle on that title. Then delete both `QA … Offline` and `QA … Online` goals.
- [ ] **Recovery.** Add a third goal `QA Third`. Verify three goals on both devices and keep a Mac export. Quit the Mac app. On the phone delete both standard goals, then the North Star, via each editor’s **Delete Goal**. Allow upload to finish. Reopen on Mac. The drop from three goals to zero should pause edits at **Can’t open your data**. Inspect **Browse Recovery Copies…**. Use **Restore from File… → Choose Backup…** with the three-goal export. Verify all three goals and markers on both devices after relaunch.
- [ ] **Account isolation.** On the Mac import a synthetic genome file under **A** and verify the scan on both devices. Confirm that the earlier recovery copies are available. Quit the Mac app and switch the disposable login to **B**, retaining the app sandbox. Reopen and expect a different-account warning with **Try Again** as the only recovery action. Verify that retry cannot open data, browse or export backups, restore a file or reveal a genome scan. Check **B** from a clean test login for unintended documents or genome files. Return the Mac to **A** and verify the original goals, scan and recovery copies are still available.

## Missing document on launch

Use only the disposable account and fictional data from this test. Keep the exports above. Quit both apps before renaming the test document.

- [ ] **Automatic repair.** Verify both devices have the same revision. Rename the test account’s `MortalLoom.json` to an unused name such as `MortalLoom 8.json`. Once the rename reaches the phone, open MortalLoom. Leave it active without tapping anything. Expect the saved goals immediately, then automatic recovery after the five-second grace period and the next sync check. Verify the numbered file is intact and the main file returns with both markers.
- [ ] **Edit during recovery.** Repeat with a new numbered name while the app is open. Save a note before recovery. Confirm the note reaches the Mac and the numbered original stays unchanged.
- [ ] **Ambiguous copies.** With both apps closed, rename the main file again and put a more recently modified, different test export under another numbered name. Verify no automatic creation. On the phone, choose **Recovery → Review iCloud Copies…**, inspect the counts and cancel. Return the original filename on the Mac. The notice should disappear on the phone without a tap.
- [ ] **Clean device.** Repeat the rename with a clean sandbox on the receiving device. Verify no onboarding or automatic writes. Select **Review iCloud Copies…**, choose the expected test copy and confirm **Use This Copy**. Verify the main file returns, the chosen original remains intact and no export or file picker was required.

## Restore from a device backup

Use a second test iPhone, or erase the test phone, signed in to account **A**. Keep the exports above.

- [ ] **Restored copy waits for iCloud.** Note the goals on both devices, then back up the phone with a Finder backup or iCloud Backup. Add a goal `QA After Backup` on Mac and let it upload. Restore the backup to the erased or second phone, open MortalLoom as soon as it appears and leave it active. It must not report a different account. It may show **Checking iCloud copies** first, and then opens without a tap once the file arrives. Expect `QA After Backup`, no onboarding, no edit that reverts the Mac and no `MortalLoom 2.json` or conflict in the container. **Settings → Browse iCloud Recovery Copies…** should list the older restored copy as **Earlier local copy**. Do not choose **Restore This Device’s Copy…** during this check. Record whether the waiting screen appeared. Mark **Blocked** if the file arrived before the first launch.

## Genome replacement and deletion

Use two synthetic variant files with distinct variant counts and different known findings. Keep the Genome page open on the receiving device. Run Reset All Data last.

- [ ] **Replace a scan.** Import the first file on the phone and wait for both devices to show it. Import the second file on the Mac. If the new scan arrives before its file, the phone should show a waiting message and clear the old findings. When the file arrives, check that the phone refreshes without reopening the page. The variant count and visit PDF should reflect only the second file. Compare `genomeScanRecord.importID` in fresh exports on both devices with the `genomeImportID` comment in the test file in iCloud. If the waiting state was too short to observe, record that part as **Blocked**.
- [ ] **Replace while offline.** Disconnect the phone and import the first file there. Quit and reopen the app while still offline. Reconnect. Confirm both devices agree on the import ID and findings. An older file on the Mac must not overwrite the phone's new scan.
- [ ] Import the file on the phone. After the scan appears on the Mac, disconnect the Mac and import again there. Use **Remove Genome Data** on the phone. Reconnect the Mac and confirm the scan and raw file disappear on both devices even if the offline copy uploads late. Relaunch both apps and check again.
- [ ] **Restore a pre-deletion export.** With three test goals present, import the synthetic file again. Keep a private Mac export that includes the scan. Remove the genome on the phone and wait for both devices to reflect the deletion. Record `genomeDataRemovedAt` from a new export. Repeat the three-goal recovery check above, this time choosing the export with the scan. After sync and relaunch, verify the three goals returned, the deletion marker did not decrease, neither export contains `genomeScanRecord`, and neither device shows the deleted scan or raw file.
- [ ] After both devices see the deletion, reimport. Confirm the scan survives sync and relaunch. In the test container, duplicate the raw file as `genome-raw 2.txt`. Check that **Remove Genome Data** removes both files. Repeat with **Reset All Data**.

New files start with comments containing the deletion marker and a random import ID. A matching ID ties a saved scan to its raw file. Only older, unmarked copies use file modification dates to check for deletion. The simulator tests exercise clock skew without changing device clocks.

## Record results

Record build, iOS and macOS versions, date and network conditions. Use one row per check. Mark untested paths **Blocked**. Exclude exports, identifiers, tokens and screenshots.

| Check | Pass / Fail / Blocked | Automatic delivery (s) | Manual retry outcome | UI and export differences |
| --- | --- | --- | --- | --- |
| | | | | |
