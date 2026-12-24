# Holodeck quickstart

Set up your Mac once, approve your Apple TV, and play scenes from your local shader library.

## Before you start

- An Apple silicon Mac running macOS 15 or later, with the Mac app installed.
- An Apple TV running tvOS 26 or later, with Holodeck installed.
- Both devices on the same local network, with local-network access allowed for Holodeck.

If you need to build and install the apps, see [developer setup](local-shader-serving.md#developer-setup-and-testing).

## 1. Get your shader folder

Get [HolodeckShaders](https://github.com/hbmartin/HolodeckShaders): on its **main** branch, choose **Code → Download ZIP** and unzip it on your Mac. An existing local copy also works.

Choose the folder containing these items:

```text
HolodeckShaders-main/
├── index.json
├── shared/
└── shaders/
```

The Mac generates previews in its own cache. Generated previews are not committed to the shader repository.

Downloading the folder may need internet on your Mac. Transfers between the apps use your local network.

## 2. Configure the Mac

1. Open the Mac app's **Settings → Shader Library**, available through the **Shader Library** toolbar button.
2. Click **Choose Folder…** and select the folder containing `index.json`, `shared/`, and `shaders/`.
3. Allow local-network access if macOS asks.
4. Wait for **Serving shaders on the local network.** Your scenes should also appear in the Mac viewer.

Keep the Mac awake and the app running while the TV downloads. Closing its viewer window keeps sharing active. The app remembers your folder.

## 3. Approve your TV and play

1. Open Holodeck on Apple TV and allow local-network access if asked.
2. One available Mac connects automatically; with several, choose yours.
3. Compare the six-digit code on the TV with the request in the Mac's **Settings → Shader Library**.
4. When the codes match, click **Approve** on the Mac. If they do not match, click **Decline**.
5. Wait for the library to download and the default scene to play. The approval is saved for future connections.

Press **Back** to open the Gallery, browse with directional controls, and press **Select** to play. The most recently updated scenes come first. Select the playing scene to return to it, or press **Back** again to leave the app.

## Publish changes and manage access

After editing files, click **Reload Shaders** on Mac. The folder also reloads at startup. Edits stay unpublished until reload; errors name the offending file and preserve the previous library.

On TV, open the picker and choose **Refresh from Mac**. Automatic checks run at launch, foreground return, and reconnection. Updated source takes effect when you select the scene or on a subsequent launch; current playback continues during updates.

To switch hosts, select **Connected to [Mac name]** in the TV picker, choose a Mac and approve the new connection. The button reads **Change Mac** when disconnected. To stop downloads, click **Revoke** under the Mac's **Approved TVs**. Cached scenes remain playable.

## When the Mac is unavailable

Cached scenes play while the Mac app is closed or the Mac is asleep. New downloads need the Mac. Missing previews use color gradients. A remembered Mac stays selected until you choose another. If it is unavailable and other Macs appear, the TV opens the chooser after five seconds. Brief interruptions, such as Control Center, preserve pairing and the connection.

With no usable cache, the TV needs the configured Mac app and approval if it has not paired yet. tvOS can evict caches; an available Mac lets it download again.

## Troubleshooting

| What you see | What to do |
| --- | --- |
| Searching or disconnected | Wake the Mac, open its app, and check the serving status. Use the same network; guest-network/device isolation can prevent discovery. Try **Change Mac → Search Again**. |
| Local-network permission denied | Allow Holodeck local-network access in that device's system Settings, then return to the app and retry. |
| Waiting for approval | Compare both codes in the Mac's **Shader Library**, then click **Approve** when they match. |
| Folder/reload error | Choose the folder containing `index.json`, fix the named missing/invalid file, then click **Reload Shaders**. |
| Incompatible versions | Update both the Mac and TV apps to compatible versions. |
| The Mac's identity changed | Use **Change Mac**, choose your Mac again, and compare the new codes before approving. |
| Access declined or revoked | Use **Refresh from Mac** and approve its matching code on Mac to restore downloads. |

For authoring requirements, see [the workflow guide](shader-catalog-workflow.md). For how discovery, pairing, and downloads work, see [the technical reference](local-shader-serving.md).

## Request a shader change

In the local Mac build, choose **File → Request New Shader…**. Describe the scene and optionally attach the one currently playing as a reference. Follow the job and answer clarifications in **Shader Requests**. After publication, choose **Play Result** or **Export Shader Source…**. From the viewer, **File → Export Shader Source…** saves the playing shader as one assembled `.metal` file in either Mac build.

On Apple TV, press **Select** during playback, or choose **New Screensaver** in the Gallery. If a menu appears, choose **Describe with Text**. Enter a change or describe a new scene, then press **Done**. **Back** closes the keyboard and discards the text. The TV captures the scene as it looked when the keyboard opened. A clarification may ask you to choose an answer or enter more detail. The completion message says whether the output is new or edited and discloses any runtime approximations.

To base a request on a drawing, an album cover or something else in the room, choose **New Screensaver → New from Photo** in the Gallery. If the camera isn’t connected yet, tvOS helps you connect an iPhone or iPad. Press **Select** to start a three-second countdown, then choose **Use Photo** or **Retake**. Describe what you want from the photo, or press **Done** with an empty field to create a scene inspired by it. **Back** in the camera returns to the Gallery, and **Back** in the keyboard discards the text and photo. Your Mac sends the photo to Codex and deletes its own copy when the request finishes, fails or is cancelled. Codex’s session history and the service it uses may keep the image. This needs an Apple TV 4K (2nd generation or later), an iPhone or iPad with iOS or iPadOS 17 or later, and a Mac app that supports photos; otherwise the button is hidden.

First enable **Codex Shader Requests** in Mac Settings. Select an explicit model and verify setup. Codex must be logged in; Git must have credentials and identity; Python 3.9 or later and Xcode's macOS/tvOS Metal compilers must work. The selected checkout must be clean, include the latest `origin/main`, and have the native shader-tool/preview migration completed. A successful request push also publishes local commits on the current branch. Requests are disabled until this setup succeeds. The app manages that checkout and pushes verified results directly to main.

Manual requests show progress over playback and finish after the TV plays the result. The Gallery and new requests are locked while the Mac is connected. **Back** leaves the app without stopping the request. If the Mac disconnects, cached Gallery browsing becomes available; reconnecting restores the request lock. Backgrounding the TV leaves the Mac working and defers delivery. Keep the Mac awake for execution.

Open **HolodeckMac → Shader Requests** to inspect queued/running jobs, logs, commits and visual evidence. You can cancel queued work there. There is no TV cancellation or history browser. Finished records remain until you delete them.

If **Checkout Recovery** appears, repair the named problem and choose **Retry Recovery**. Preserved work resumes when requests are enabled and the Mac is awake. A pending detachment finishes detaching instead. Detachment keeps files and evidence, and stays pending if processes cannot be stopped. Recovery must finish before deleting its records or reusing that checkout. **Rebuild Library** uses the last successfully selected folder; a failed folder selection retains the previous library.

The TV also requests performance improvements for sustained slow playback. Those requests allow browsing. If the resulting scene is still slow, Retry schedules another improvement with manual priority; Dismiss suppresses automatic requests for that scene until the next TV launch.
