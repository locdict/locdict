# Making a release

For the person who builds a release. Enter all commands in Terminal, in the folder that contains this
file. Replace everything in `<angle brackets>`.

There are two ways to sign. Way A needs no Apple account. Way B needs a paid Apple Developer account
and has Apple check the app (notarization). Steps 1 to 3 and 5 to 6 are the same for both.

## 1. Set the version

Edit `Config/Identity.xcconfig`: `MARKETING_VERSION` is the version users see, for example `1.0.1`.
Raise `CURRENT_PROJECT_VERSION` by one.

Expected: the window of the disk image from step 4 shows the new version in its title. The file is
always named `LocDict.dmg`, so that a link to the latest release stays the same.

## 2. Check the third-party notices

`THIRD-PARTY-NOTICES.md` must list every library and every model with its current version. The app
shows copies of this file and of `LICENSE`. After a change to the notices, update the copy:

```sh
cp THIRD-PARTY-NOTICES.md App/Resources/ThirdPartyNotices.txt
```

Expected: no output. `scripts/check.sh` in the next step stops if a copy differs from its original. It
does not notice a component that is missing from the list.

## 3. Run the checks

```sh
scripts/check.sh
```

Expected: the last line is `== All checks passed`.

```sh
scripts/check-release.sh
```

Expected: the last line is `== Release check passed`. This shows that the development log, which writes
dictated text to a file, is not part of the released app. As a cross-check, the script also makes a development build
and makes sure that this code is found there.

## 4. Build, sign and package

### Way A: without an Apple account

**Once:** create the signing identity. Use a private folder outside the source code.

```sh
scripts/make-signing-identity.sh "<private folder>" "<name>"
```

Expected: `Identity "<name>" created in <private folder>`. If the folder already has an identity, the
script says so and changes nothing. The name becomes part of the signature, and everyone who has the
app can read it there.

Keep this folder, keep a copy of it, and keep it private. macOS ties the permissions of an app to its
signature, so without the same identity the next release is a new app to macOS; and whoever has the
folder can sign an app that macOS takes for this one.

**For every release:**

```sh
scripts/package.sh --identity "<private folder>" --out "<output folder>"
```

Expected: a line that starts with `== Package:` and names `LocDict.dmg`, then its checksum.
Further up, the line that starts with `Requirement:` must be the same as in the previous release. It
shows what macOS recognizes the app by.

Consequence for users: macOS refuses to open the app at first. They allow it once under System
Settings → Privacy & Security → "Open Anyway". The README explains this.

### Way B: with an Apple Developer ID

> **Prepared, not yet run in this project.** The expected results below come from Apple's tools and
> their documentation, not from a run.

The certificate "Developer ID Application" must be in your keychain, together with its private key.

**Once:** store the credentials for Apple's notary service. The command asks for an app-specific
password, which you create in your Apple account.

```sh
xcrun notarytool store-credentials "<profile name>" --apple-id "<Apple ID>" --team-id "<team id>"
```

Expected: the credentials are checked and saved in your keychain under the profile name.

**For every release:**

1. Build, sign and package:

   ```sh
   scripts/package.sh --developer-id "Developer ID Application: <name> (<team id>)" --out "<output folder>"
   ```

   Expected: a line that starts with `== Package:`, then the checksum.

2. Sign the disk image. `package.sh` signs the app but not the disk image, and the check in step 5
   looks for a signature on the disk image itself:

   ```sh
   codesign --sign "Developer ID Application: <name> (<team id>)" --timestamp "<output folder>/LocDict.dmg"
   ```

   Expected: no error message.

3. Send the disk image to Apple and wait for the result:

   ```sh
   xcrun notarytool submit "<output folder>/LocDict.dmg" --keychain-profile "<profile name>" --wait
   ```

   Expected: the status `Accepted`. For any other status, read the reasons with
   `xcrun notarytool log <submission id> --keychain-profile "<profile name>"`.

4. Attach Apple's ticket to the disk image, so that macOS can check it without the internet:

   ```sh
   xcrun stapler staple "<output folder>/LocDict.dmg"
   ```

   Expected: a message that the action worked.

5. Check the result the way macOS does:

   ```sh
   spctl --assess --type open --context context:primary-signature -v "<output folder>/LocDict.dmg"
   ```

   Expected: `accepted`, with `Notarized Developer ID` as the source.

6. Write the checksum again. Signing and stapling have changed the disk image, so the file that
   `package.sh` wrote no longer matches:

   ```sh
   (cd "<output folder>" && shasum -a 256 "LocDict.dmg" > "LocDict.dmg.sha256")
   ```

   Expected: no output.

### Changing from way A to way B

This changes the signature of the app: users have to grant the permissions once more. Say so in the
release notes. `README.md`, `README.de.md` and `Installation.txt` describe way A (the message that Apple
could not check the app, "Open Anyway", "Not notarized"): change these passages as well.

## 5. Check the checksum

```sh
(cd "<output folder>" && shasum -a 256 -c "LocDict.dmg.sha256")
```

Expected: `LocDict.dmg: OK`.

## 6. Publish

Publish these two files, and nothing else from the output folder:

- `LocDict.dmg`
- `LocDict.dmg.sha256`

Never publish the private folder with the signing identity.

The address of the project is written down in four places: in the links of `README.md`,
`README.de.md` and `Installation.txt` (download, feedback, more help), and in
`App/Support/ProjectLinks.swift`, from where the menu of the app opens the releases page with "Check
for a New Version…". When the project moves, change all four before step 3: the last one is built
into the app.

`Installation.txt` is packed into the disk image. It repeats the steps of the README as plain text:
when a step changes there, change it here too.

## Before publishing

### Not yet verified on a real device

- That the permissions survive an update when both versions are signed with the same identity.
- Notarization (way B).

Remove a point from this list only after it has been tried on a real Mac.
