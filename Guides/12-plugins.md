# Plugins

A plugin can label controls, add commands and decide which changes to announce. Start with an app profile.
It uses JSON files and needs no programming. If you have enabled optional scripts, review the permissions before approving one.

Press **Command Control M**, then choose **Plugins**. In older setups choose **Tools**, then **Plugins**.

## Using one

- **Fixes that come with TurnOver**: ones people shared and the project accepted. They're simply there, and listed in
  the plugins menu as "comes with TurnOver".
- **Plugin library** offers **NVDA Keys** and **JAWS Keys** offline. [Keyboard styles](keyboard-styles.html) explains how to install and use each one.
- **Install from a folder or the clipboard**, in the same menu, for one someone sent you.
- If a plugin provides controls, open its name under **Plugins** to use them.
- **Reload plugins** after editing one.

## Finding a download

1. Open **Plugins** in the TurnOver menu.
2. Choose **Plugin library**.
3. Choose **Browse plugins**. TurnOver brings updates and plugins for apps on this Mac near the top.
4. Open a plugin. **About and instructions** tells you who made it and how to use it.
5. Press Return on **Install** or **Update** when you are ready. Escape cancels the download.

An app profile takes effect without restarting TurnOver. To remove one, open its name in **Plugins** and choose **Remove**. The folder goes to the Trash. TurnOver leaves profiles you installed yourself or edited in place alone.

**Natural Voices** is an optional download for VoiceOver on Apple silicon with macOS 15 or later. It adds 25 English voices. After the download is verified, choose **Add Natural Voices to VoiceOver** to install the voice app in your Applications folder. You choose the voice in VoiceOver Utility under Speech. Your current voice stays selected until you change it.

If you already have the voice app, **Verify download** checks a new copy without replacing yours. To remove the voice app, first select a different voice in VoiceOver Utility. Then move **TurnOver Phonon Voice Trial** from your Applications folder to the Trash.

## Making one

1. Switch to the app and open **Plugins** in the TurnOver menu.
2. Choose **Write a plugin for this app yourself**: TurnOver makes a starter folder with the guide, a snapshot of the
   app's window and its menus, so you can see what the app calls things.
3. Or choose **Make a plugin with** an AI: TurnOver gives it the window's labels, text and menus and its own log, with
   your typing and speech left out, and the AI writes the first draft. You read and change it.
4. Edit the files, then **Install my plugin from its folder**. Reload after each change.

The format is in [the plugin guide](https://github.com/TurnOver-For-Mac/turnover/blob/main/PLUGIN-GUIDE.md): what a
manifest holds, how a rule names a control, how a key is given a command, and the checker that finds mistakes.

## Sharing one

The quickest way is a fix made in TurnOver itself (VO-Slash with VoiceOver keys, or This app, Change the item I'm on):
choose **Share my changes on GitHub** in its list. TurnOver copies the fix and opens a short form. Fixes the project
accepts come with TurnOver for everyone. [Helping TurnOver read your apps](helping-turnover.html) has the steps.

You can also submit an app profile for review. The [TurnOver plugin repository](https://github.com/TurnOver-For-Mac/turnover-plugins) has the submission guide and current library status.

## Shared controls

Leave speech, keyboard recovery and secure fields to the reader. Use **Open the plugin guide** for the profile format.
Try a new profile in a test window without private information. Choose **Reload plugins** after making changes.
