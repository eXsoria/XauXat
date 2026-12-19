# Localization

## Creating localization keys

There are three ways XCode generates localization keys from strings:

1. Automatically, from the texts used in standard components `Text`, `Label`, `Button`, etc.

2. All strings passed to view variables and function parameters declared as `LocalizedStringKey` type. Only string constants (possibly, with interpolation) or other variables of type `LocalizedStringKey` can be passed to these parameters. See, for example, ContentView.swift.

3. All strings wrapped in `NSLocalizedString`. Please note that such strings do not support swift interpolation, instead formatted strings should be used:

```swift
String.localizedStringWithFormat(NSLocalizedString("You can now send messages to %@", comment: "notification body"), value)
```

## Adding strings to the existing localizations

1. Choose `Product -> Export Localizations...` in the menu, choose `ios` folder as the destination and `SimpleX Localizations` as the folder name, confirm to overwrite it (make sure not to save to subfolder).
2. Add `target` keys to the localizations that were added or changed.
3. Choose `Product -> Import Localizations...` for any non-English folders - that would update Localizable files.

Localizable files values can be edited directly, the changes will be included in the next export. Following the process above though guarantees that all strings are localized.

## Development

Make sure to enable the option `Show non-localized strings` in `Product -> Scheme -> Edit scheme...` menu - it will be showing all non-localized strings as all caps.

Read more about editing XLIFF and string files here: https://developer.apple.com/documentation/xcode/editing-xliff-and-strings-files

## XauXat iOS checks

iOS chooses an available localization from the user's preferred languages, including the per-app language override. English is the development language. Keep user-supplied names, chat contents and identifiers verbatim. Give SwiftUI complete phrases, including emphasis, so translators can reorder words. Use `String(localized:)` when a view takes a resolved String.

Run `python -X utf8 scripts/ios/audit-localizations.py` from the repository root. It checks core keys, duplicates and format arguments in the 17 non-English app and extension catalogs. Add `--gaps pt` to print missing static keys or `--strict` to fail on any reported gap. This scan approximates coverage. It misses interpolations, custom wrappers and runtime strings and can count unused legacy screens. Export with Xcode for the full key set. Existing iOS and shared translations reused here require language review, particularly Brazilian and European Portuguese terminology.

In Xcode, test with Portuguese, another supported language and an unsupported language with English second. Check onboarding, the conversation swipe menu, app lock, VoiceOver labels, permission prompts, sharing and notification banners. Verify dynamic type and that contact names and message contents never change with the language.

## XauXat catalog checks

Run `python3 scripts/ios/audit-localizations.py --strict` at the repository root.
Use the option `--gaps pt` to list missing literals for a particular language.
The audit checks static Swift keys, duplicate entries, format arguments and the
HTTPS scheme. It does not evaluate interpolated strings, dynamic keys, plural
rules, accessibility in context or layout. Use Xcode export and the simulator
with the desired app language for these checks.

The additional translations use existing project translations and offline
machine translation (MADLAD-400 3B MT), with manual edits. Have native speakers
review these drafts before distribution, especially destructive confirmations,
PIN policies and subscription terms. Check Portuguese regional wording too.
