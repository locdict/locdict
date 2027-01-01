# LocDict

**LocDict writes what you say.** You hold a key, say your sentence and let go: the sentence is in your email, your
letter or your message.

Everything happens on your Mac: the app sends neither your voice nor your text over the internet.

[Deutsche Fassung](README.de.md)

<p align="center"><img src="docs/images/try-it-out-en.png" width="520" alt="The LocDict window during setup, step “Try It Out”: hold the dictation key, say a sentence, let go of the key"></p>

## What the app does

- **Dictate where you write:** the text appears where your cursor blinks, in the app you are working in.
- **One key is enough:** you hold the dictation key for as long as you speak. If you prefer, press it once to start and
  once more to stop.
- **Everything stays on your Mac:** the app saves no recordings and no dictated text.
- **Up to four speech models:** a speech model is the part that turns speech into text. Apple's is part of your Mac.
  Depending on your Mac, you can download two or three more, and we recommend one of them.
- **Your own terms:** if the app keeps getting a word wrong, you enter it in a list once. From then on the app replaces
  it by itself.
- **Clean text:** the app takes care of the capital letter at the start and the period at the end.
- **Read along:** a small window can show the text while you are still speaking.
- **Quiet while you speak:** the app can mute music and other sound for as long as you dictate.
- **English and German:** you switch the language of the app with the two flags at the top right of the settings.
- **Free.** No account, no advertising.

## Will it run on my Mac?

Click the Apple logo in the top left corner of your screen, then **About This Mac**.

- Next to **Chip** it must say "Apple", for example "Apple M2". If it says "Processor" and "Intel", LocDict does not run
  on this Mac.
- Next to **macOS** the number must be 26 or higher. If it is lower, an update may help: System Settings → General →
  Software Update.

## Install

1. **Download and open.** Click
   [**Download LocDict**](https://github.com/locdict/locdict/releases/latest/download/LocDict.dmg).
   If Safari asks whether you want to allow downloads, click **Allow**. Then open the **Downloads** folder in the Finder
   (the blue face at the bottom of your screen) and double-click **LocDict.dmg**.
2. **Drag it to "Applications".** A small window opens. In it, drag LocDict onto the **Applications** folder with the
   mouse. That is the folder where the apps of your Mac are kept.
3. **Open it for the first time.** In the Finder, open the **Applications** folder and double-click LocDict. Your Mac
   stops the app and says that Apple could not check it. This message appears because the app has not been submitted to
   Apple for checking; Apple requires a paid developer account for that. It does not mean that something is wrong with
   the app: the complete program code is on this page, and anyone who knows how can read what it does. Click **Done**, not *Move to Trash*.
4. **Choose "Open Anyway".** Click the Apple logo in the top left corner, then **System Settings**, and there
   **Privacy & Security** on the left. Scroll all the way down. Next to LocDict, click **Open Anyway**, and once more in
   the next window. If your Mac asks for a password, it is the one you use to log in to your Mac. If the button is
   missing, open LocDict once more as in step 3 and look again.

Now the **LocDict** window opens; it can take a moment to appear. At the bottom it says "Step 1 of 3".

## Set it up

The window takes you through three steps. You allow the app two things and try dictating once.

1. **Allow the microphone.** Click **Allow…** Your Mac asks whether LocDict may use the microphone. Without the
   microphone the app cannot hear you; it listens only while you dictate. Click **Allow**. The window now shows a green
   check mark and "Allowed". Click **Continue**.
2. **Allow inserting text.** With this permission, LocDict types the text for you at the place where your cursor
   blinks. You can also skip this step by clicking **Later**. LocDict still works; you just have to paste the text
   yourself after each dictation. To do that, hold the Command key (⌘) and press V.

   Depending on your macOS, the window shows one of two names.

   **System & App Protection Override** (macOS 27.3 or later): under this name your Mac shows red warnings about
   everything an app could do with it. Apple uses this name for any app that types for you in other apps. LocDict uses
   the permission only to read the text field you are writing in and to insert your dictation there.
   - In the LocDict window, click **Open System Settings**. A list of apps opens.
   - Click **+** below the list and choose **LocDict**; it is in the "Applications" folder. If your Mac asks for a
     password, it is again the one you use to log in to your Mac.
   - Your Mac now lets you choose. Choose **Override System Protections**, not "Choose Apps": LocDict should be able to
     insert text in every app you write in. After that your Mac shows the warnings. Confirm each of them with **OK**.
   - The LocDict window now comes to the front by itself and says "Allowed". If you do not see it, it is behind
     System Settings: move that window aside. In the LocDict window, click **Continue**.

   **Accessibility** (older macOS): click **Allow…** Your Mac shows a message. Click **Open System Settings**, in that
   message or afterwards in the LocDict window, and turn on LocDict in the list. The LocDict window then comes to the
   front by itself. Click **Continue** there.

   The same steps are in the LocDict window, too. You do not need the line **Input Monitoring** further down in the
   window for now. More about it is under "What the app may do, and why".
3. **Try it out.** At first you dictate with Apple's speech model.
   - The line **Language** shows the language you are about to speak. If it is not the right one, click it and choose
     yours.
   - If the line **Apple** in the window says "Language pack missing", first click **Download** next to it and wait
     until it is done.
   - Hold the **right Option key**: it is the second key to the right of the space bar, marked ⌥ (it also says "option"
     or "alt"). Say a sentence and let go of the key. After a moment your sentence is in the large field. If you chose
     **Later** in step 2, then press ⌘ and V to paste it there.
   - In the line **Cohere Transcribe 2.0 Nano**, LocDict offers another speech model, the one we recommend. You do not
     need it to get started. Of the models you can download, only a much larger one was more accurate in our
     measurements. Click **Download** if you would like to try it: the app then gets about 510 MB from the internet
     and uses the model by itself afterwards. You don't have to wait; the download continues in the background. You
     can also do this later.
   - If you want LocDict to start automatically whenever you turn on your Mac, tick the box next to
     **Open at login**.

   Click **Finish**.

The window closes. LocDict has no icon in the Dock at the bottom. You find the app at the very top of the screen, on
the right in the line with the clock: there is a small microphone now.

Is the app still downloading the recommended model? To see how far it is, click the microphone, then **Settings…**,
**Dictation** and **Manage Models…** Once it is downloaded, your Mac prepares the model; during that time the app shows
an hourglass in place of the microphone.

## Dictate

1. **Click where the text should go.** For example in a new email. The cursor blinks.
2. **Hold the right Option key (⌥) and speak.** A small display says **Recording…** Speak at your normal pace.
3. **Let go.** The display says **Processing…** After a moment your text is there. If you have not allowed inserting
   text, press ⌘ and V to paste it.

Did your text not end up where you expected? Click the microphone at the top, then **Copy Last Dictation**. Then
paste it with Command (⌘) and V.

Everything else is in the settings: click the microphone at the top, then **Settings…**

<p align="center"><img src="docs/images/settings-en.png" width="560" alt="The settings of LocDict, section “Controls”: dictation keys, mode, sounds, status indicator"></p>

## What the app may do, and why

- **Microphone:** the app listens only while you dictate, and for a split second afterwards, so that the last word
  arrives completely. It saves no recordings.
- **Inserting text** (Apple calls it "System & App Protection Override", on an older macOS "Accessibility"): LocDict
  uses it to read the text field at your cursor and to type your dictation there. Without this permission the app puts
  the text on the clipboard, and you paste it with ⌘ and V.
- **Input Monitoring** (only if needed): if the dictation key does not respond in a certain app, this permission can
  help. LocDict then watches only for special keys such as the Option key. It does not see which letters you type.
- **Internet:** the app connects to the internet for one purpose only: to download a speech model, from the site
  huggingface.co. It does so when you click **Download**, or when the model you use is missing. After that you dictate
  without the internet, too. The language pack for Apple's model is downloaded by your Mac itself, from Apple.
- **What is on your Mac:** your settings, your word list and the downloaded speech models, plus copies of the models
  that your Mac makes for itself. The latest dictated text stays in memory until you quit the app, so that you can copy
  it again.

## Good to know

- **Speech models:** you change the model under Settings → **Dictation** → **Model**. You download or remove others
  there with **Manage Models…**

  | Model | Size | For which Mac |
  |---|---|---|
  | Apple | part of macOS | every Mac |
  | Cohere Transcribe 2.0 Nano (recommended) | about 0.5 GB | every Mac |
  | Parakeet Ultra | about 0.6 GB | every Mac |
  | Cohere Transcribe 2.0 | about 4.3 GB | M4 chip or later and 16 GB of memory |

  Your Mac prepares a downloaded model the first time, which can take half a minute. In doing so it keeps a copy of
  its own of every model you have used. With all three models downloaded, that took about 3.8 GB more on our test Mac.
- **Another key, or press once instead of holding:** Settings → **Controls**. Under **Dictation keys** you choose the
  key, under **Mode** between **Hold** and **Toggle**.
- **Your own terms:** Settings → **Correction** → **Add Entry…** You enter how the app gets the word wrong and how it
  should be. You see and change the whole list with **Edit List…**
- **Clean up text:** Settings → **Correction**. **Light** takes care of spaces, the capital letter at the start and
  the final period. **Thorough** also capitalizes after each sentence and turns a spoken "new line" or "new paragraph"
  into a line break. These are fixed rules, not artificial intelligence.
- **Read along:** Settings → **Controls** → **Show text while you speak**. The window appears where you last placed
  it, at the size you gave it. The text is inserted only when you finish the dictation.
- **Sounds and silence:** under Settings → **Controls** you turn on **Sounds at start and stop**, and with
  **Mute other sound while dictating** you turn off music and other sound for as long as you speak.
- **Wireless headphones** often turn on their microphone with a delay, and the start of the sentence is missing then.
  That is why LocDict takes the built-in microphone of your Mac if there is one. You can change this under Settings →
  **Dictation** → **Microphone**.
- **What we tested with:** a MacBook Pro (M5 Max) with macOS 27.3 and a Mac mini (M2, 8 GB of memory) with macOS 27,
  dictating in German. We have not yet tried other languages, other Macs or macOS 26.

## If something goes wrong

- **I cannot find LocDict:** there is no icon in the Dock at the bottom. Look for the small microphone at the top right
  of the screen. If it is missing, double-click LocDict in the "Applications" folder. After you restart your Mac, this
  is needed again. To have it start automatically, turn on **Open at login** under Settings → **General**.
- **The key does nothing:** hold the right Option key, not the left one. If you closed the setup window early, click
  the microphone at the top, then **Continue Setup…** If it fails only in one certain app, open Settings →
  **General**, click **Allow…** (or **System Settings…**) next to **Input Monitoring** and turn on LocDict in the list.
- **The text does not appear by itself:** if you see the window "LocDict can’t insert text yet", or the display says
  **Text is ready (⌘V)**, your dictation is on the clipboard. Paste it with ⌘ and V. If LocDict should insert text by
  itself from now on, click **Open System Settings** in that window and go on as under "Set it up", step 2. If the
  window is closed already, you find the same way under Settings → **General** in the section **Permissions**.
- **No text comes, or "No text recognized":** after pressing the key, wait a brief moment before you speak. Or turn on
  the sounds (see "Good to know") and speak after the sound. Check under Settings → **Dictation** → **Microphone**
  which microphone is chosen.
- **A word is always wrong:** enter it in your word list (see "Good to know").
- **A model cannot be downloaded:** check your internet connection. Then, under Settings → **Dictation** →
  **Manage Models…**, click **Download…** (or **Download Again…**) next to the model once more and confirm with
  **Download**. Is there enough
  free space on your Mac? The largest model needs more than 4 GB, plus the copy that your Mac makes.
- **"LocDict is damaged":** move LocDict and the downloaded file "LocDict.dmg" (in the "Downloads" folder) to the Trash and
  download the app again.

## Remove

1. **Quit the app.** If **Open at login** is turned on under Settings → **General**, turn it off. Then click the
   microphone at the top and **Quit**.
2. **Move it to the Trash.** Drag LocDict from the "Applications" folder to the Trash.
3. **Free the space.** The speech models and your settings are in two folders, which can add up to several gigabytes.
   In the Finder, click **Go** at the top of the screen, then **Go to Folder…** Copy the following line, paste it
   there and press Return:

   ```
   ~/Library/Application Support
   ```

   There you find the folder **com.locdict.mac**. If you would like to keep your word list, open the folder and copy
   the file **vocabulary.txt** to another place, for example the desktop. Then drag the folder **com.locdict.mac** to
   the Trash. Enter this line in the same way and drag the folder **com.locdict.mac** there to the Trash as well, if
   there is one:

   ```
   ~/Library/Caches
   ```

## For experts

- **Not notarized:** the app is signed, but not notarized by Apple and not in the App Store.
- **Network:** the app downloads speech models from huggingface.co and nothing else. After a redirect, large files
  come from addresses under huggingface.co and hf.co. As with every download, the provider sees the IP address. The
  app does not look for new versions by itself: **Check for a New Version…** in the menu only opens the page with the
  releases in the browser.
- **Inserting:** with the setting **Typing**, the app writes the text into the field at the cursor. With
  **Clipboard (⌘V)** it puts the text on the clipboard for a moment and then puts back what was there before. If the
  text cannot be inserted, it stays on the clipboard.
- **Data:** settings, word list, downloaded models and the accesses for other programs are in
  `~/Library/Application Support/com.locdict.mac`. macOS keeps prepared copies of the models in
  `~/Library/Caches/com.locdict.mac`. Position and size of the read-along window are in the preferences of the app.
- **Last traces:** while the app is still installed, click **Reset Permissions…** under Settings → **General** and
  confirm; the app then starts again. Quit it and delete it after that. In Terminal,
  `tccutil reset All com.locdict.mac` removes the same entries. `defaults delete com.locdict.mac` deletes the preferences. If you set up the skill for Claude Code, also delete
  `~/.claude/skills/locdict`.

### Use with an AI program (MCP) and from the command line

Other programs can ask LocDict for its status and its list of models. If you allow it, they can also have audio files
turned into text. LocDict must be running. The interface is off until you turn it on. It works only on your Mac and
only with an access key.

**Create an access:**

1. Open Settings → **General** and turn on **Interface for programs**.
2. Click **Add Access…** and enter the name of the program. Turn on **Transcribe audio files** if the program may do
   that.
3. Click **Create** and copy the key. It is shown only this once.

Each program gets its own access. You can remove an access in the same place at any time.

The key works like a password, and it is stored readable in the settings of the AI program. Any software that runs in
your user account could read it there and use the interface with the rights of that access. Give an access only the
rights it needs, and remove it when you no longer use the program: its key stops working at once. A program that has
an audio file transcribed receives the text. What happens to it there is up to that program.

**AI programs (MCP):** the program starts the helper tool inside the app with the argument `mcp`. The key goes into
the environment variable `LOCDICT_ACCESS_KEY`. Many programs take an entry like this one, the exact form depends on
the program:

```json
{
  "mcpServers": {
    "locdict": {
      "command": "/Applications/LocDict.app/Contents/Helpers/locdict",
      "args": ["mcp"],
      "env": { "LOCDICT_ACCESS_KEY": "<your access key>" }
    }
  }
}
```

The server offers `get_status` and `list_models`, and `transcribe_audio_file` if the access allows it. If it cannot
reach the app (it is not running or the interface is off), or if the app refuses the key, it lists all three; a call
then says what is wrong.

**Guides for AI programs:** the app contains two text files in `/Applications/LocDict.app/Contents/Resources/`.
`AgentGuide.md` explains the interface to any AI program: tell your program to read that file. `ClaudeSkill.md` is a
skill for Claude Code. To set it up:

```sh
mkdir -p ~/.claude/skills/locdict && cp /Applications/LocDict.app/Contents/Resources/ClaudeSkill.md ~/.claude/skills/locdict/SKILL.md
```

**Command line:** first set the key for this Terminal window:

```sh
export LOCDICT_ACCESS_KEY="<your access key>"
```

Show whether LocDict is busy and which model it uses:

```sh
/Applications/LocDict.app/Contents/Helpers/locdict status
```

List the speech models:

```sh
/Applications/LocDict.app/Contents/Helpers/locdict models
```

Turn an audio file into text. The text appears in the Terminal window. `--language` is optional:

```sh
/Applications/LocDict.app/Contents/Helpers/locdict transcribe recording.wav --language en
```

Show all commands:

```sh
/Applications/LocDict.app/Contents/Helpers/locdict --help
```

### Build from source

You need Xcode; we built and checked with Xcode 27. Run all commands in the folder that contains this file.

| Command | What it does |
|---|---|
| `scripts/check.sh` | Builds everything and runs all automatic tests. `--fast` leaves out the app. |
| `scripts/check-release.sh` | Checks that the development log, which writes dictated text to a file, is not part of the released app. |
| `scripts/make-signing-identity.sh` | Creates a self-signed identity for signing the app, in a keychain file of its own. |
| `scripts/build-app.sh` | Builds the app and signs it. |
| `scripts/package.sh` | Builds the released app, signs it and packs it into a disk image. |
| `scripts/make-icon.swift` | Makes the app icon set from one square picture. Run it with `swift`. |

The comment at the top of each script explains its arguments. [RELEASING.md](RELEASING.md) describes how to make a
release. Code and comments are in English.

To run the app during development, open `LocDict.xcodeproj` in Xcode. Development builds and the released app have
different names and identifiers and a different default dictation key. So they can be used side by side on the same
Mac:

| | Name | Bundle identifier | Helper tool |
|---|---|---|---|
| Development build | LocDict Next | `de.locdict.next` | `locdict-next` |
| Released app | LocDict | `com.locdict.mac` | `locdict` |

Debug builds and builds made with `--dev` also save the text of every dictation in a file on the Mac, to check the
correction, and keep a log of events without any text. The released app does not contain this code.

| Path | Content |
|---|---|
| `LocDictKit/` | Swift package with all logic: `LocDictCore` (dictation workflow, text processing, settings, model list), `LocDictAudio` (recording, muting), `LocDictEngines` (speech recognition, model downloads), `LocDictDesktop` (dictation keys, text insertion, permissions), `LocDictAgent` (interface for other programs). Among themselves, each depends on `LocDictCore` only; `LocDictEngines` also uses the FluidAudio library. The package also contains `locdict-bench`, a tool that measures the speech models; it is not part of the app. |
| `App/` | The app: user interface and assembly, no workflow logic. |
| `Helper/` | The helper tool: command line and MCP server for other programs. |
| `Config/` | Names, identifiers and version of the build, and the entitlements. |
| `scripts/` | Checking, building, signing and packaging. |

## Feedback

Found a bug, or tried it on another Mac? Please open an
[issue](https://github.com/locdict/locdict/issues) and tell us your Mac model and your macOS version. You
need a free GitHub account for that. LocDict is a spare-time project, and we cannot promise response times.

## License

[MIT](LICENSE): free to use, change and pass on. No warranty. Third-party components and speech models:
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
