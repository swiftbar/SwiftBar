[![GitHub license](https://img.shields.io/github/license/swiftbar/SwiftBar.svg)](https://github.com/swiftbar/SwiftBar/blob/master/LICENSE)
[![Latest Release](https://img.shields.io/github/v/release/swiftbar/SwiftBar)](https://github.com/swiftbar/SwiftBar/releases/latest)
[![Github all releases](https://img.shields.io/github/downloads/swiftbar/SwiftBar/total.svg)](https://github.com/swiftbar/SwiftBar/releases/)


<p align="center">
 <img width="155" alt="SwiftBar Logo" src="Resources/logo.png">
</p>

# SwiftBar

Add custom menu bar programs on macOS in three easy steps:
- Write a shell script
- Add it to SwiftBar
- ... there is no 3rd step!

You can get plugins from awesome [BitBar repository](https://github.com/matryer/bitbar-plugins), or in SwiftBar itself using the `Get Plugins...` menu item.

## How to get SwiftBar
Download from [GitHub Releases](https://github.com/swiftbar/SwiftBar/releases)

or Install with Homebrew

```
brew install swiftbar
```

Runs on macOS Monterey (12) and later.

## ...or build it from source
- Clone or download a copy of this repository
- Open `SwiftBar/SwiftBar.xcodeproj`
- Press play

## Plugin Repository

SwiftBar is bundled with a Plugin Repository. You can access it at Swiftbar → Get Plugins...

<p align="center">
 <img width="600" alt="A screenshot of SwiftBar’s Plugin Repository" src="https://user-images.githubusercontent.com/222100/110520713-d5058000-80dc-11eb-9b15-baa09cb445bf.png">
</p>

If you want to add\remove plugin or have other questions about repository content please refer to this [issue](https://github.com/swiftbar/swiftbar-plugins/issues/1).

## Creating Plugins

To add a new plugin to SwiftBar, you need to create an executable script following the required format (see below) and put it into `Plugin Folder`. 

### Plugin Folder

With the first launch, Swiftbar will ask you to set the `Plugin Folder`. SwiftBar will try to import every file in this folder as a plugin.

**Important**:
* hidden folders are ignored
* nested folders are traversed by SwiftBar, including symlinks. A symlinked folder is skipped if it would bring the total to 50 files or more, and is looked at again with the next change in the `Plugin Folder`
* `.swiftbarignore` file in the `Plugin Folder` is supported, you can use it to exclude files and folders from being imported as plugins. It has one pattern per line, and lines that start with `#` are comments. A pattern matches a file or folder by its name or by its path relative to the `Plugin Folder`:
  * `*` and `?` match within one path component, `**` matches across folders: `*.md`, `sub/**`, `**/helper.sh`
  * a folder name excludes the folder with everything in it: `lib`, or `lib/` to match only folders
* if the `Plugin Folder` is not available, for example because its disk is not connected, SwiftBar loads the plugins when the folder is back

You can hide a folder by prepending `.` or using this command `chflags hidden <folder name>`.

### Plugin Naming

Plugin files must adopt the following format:

```
{name}.{time}.{ext}
```

* **name** - Anything you want.
* **time** - Refresh interval (optional). Should be a number + duration modifier (see below)
* **ext** - File extension.

Duration modifiers:
* **ms** - milliseconds, e.g. 1ms - refresh every millisecond
* **s** - seconds, e.g. 1s - refresh every second
* **m** - minute, e.g. 10m - refresh every ten minutes
* **h** - hour, e.g. 3h - refresh every three hours
* **d** - day, e.g. 1d - refresh every day

Example filename: `date.1m.sh`

Whether you are using a plugin from the plugin repository, or creating your own, plugins will initially appear in the menu bar in no pre-determined order. However, you can reorder how they appear by holding down <kbd>Cmd</kbd> and dragging them (this process can sometimes also be used on some other non-SwiftBar icons in the menu bar too). Plugin position will be remembered unless you change the name of the plugin file, in which case they'll need to be re-positioned again.

## Plugin API

Plugin is an executable script in the language of your choice. When SwiftBar detects a new file in `Plugin Folder` it makes this file executable if needed and runs it. 

Script should produce output (`STDOUT`) in the required format (see next chapter). Script errors should be redirected to `STDERR`.

Plugin API is adopted from the [BitBar\xbar](https://github.com/matryer/bitbar), which means that SwiftBar can run any existing BitBar\xbar plugin.

### Script Output

When parsing plugin output SwiftBar recognizes the following blocks:
- **Header**: responsible for what you see in the menu bar
- **Body**: responsible for dropdown menu contents

`Header` is everything before first `---`. Each `---` after the first one will be interpreted as a menu separator.
You have one or more lines in the header.

The simplest plugin looks like this:

```bash
echo "This is Menu Title"
```

If you provide multiple titles, the provided titles will be cycled in the menu bar and shown in the dropdown menu:

```bash
echo "This is a primary Menu Title"
echo "This is a secondary Menu Title"
echo "This is a n-th Menu Title"
echo "---"
echo "This is not a Menu Title, this will be shown in the drop-down menu only"
```

Script output for both header and body is split by line (`\n`). Each line must follow this format:
```
<Item Title> | [param = ...] 
```
Where:
- **"Item Title"** can be any string, this will be used as a menu item title.
- **[param = ...]** is an optional set of parameters\modificators. Each parameter is a key-value separated by `=`. Use `|` to separate parameters from the title and spaces to separate multiple parameters.


#### Parameters

**Text Formatting**:
| Parameter | Value | Description |
| ------------- | ------------- |------------- | 
| `color` | CSS color or HEX, `light_color,dark_color` | Sets item text color. If only one color is provided, it is used for both light and dark appearance. HEX can be `#RGB`, `#RGBA`, `#RRGGBB` or `#RRGGBBAA`, with alpha last. |
| `sfcolor` | CSS color or HEX, `light_color,dark_color` | Sets SF Symbol color. If only one color is provided, it is used for both light and dark appearance. If you fame multiple SF Symbols you can provide different colors by adding index, like this `sfcolor2` |
| `font` | macOS font name | Sets font name to use in item text |
| `size` | Number | Sets item text size |
| `md` | True | Enables markdown support in menu title for `**bold**` and `*italic*` |
| `sfsize` | Number | Sets size for SF Symbol image embedded in text|
| `length`| Number | Trims item text to a provided number of characters. The full title will be displayed in a tooltip. |
| `trim` | True | Trims whitespace characters |
| `ansi` | True | Enables support of ANSI color codes. 24-bit color (`\e[38;2;r;g;bm`, `\e[48;2;r;g;bm`) sets an exact color. **Conflicts with:** `symbolize` |
| `emojize` | False | Disables parsing of GitHub style Emojis (e.g., `:mushroom:` into 🍄). **Requires:** `symbolize=false` when setting to true. |
| `symbolize` | False | Disables parsing of [SF Symbols](https://developer.apple.com/sf-symbols/) (e.g., `"SF Symbols Test :sun.max: :cloud.fill: :gamecontroller.fill: :bookmark: :sun.dust:"` → <img width="218" alt="Screenshot of SF Symbols" src="https://user-images.githubusercontent.com/222100/102021898-2d80e780-3d51-11eb-9e99-c71e92d14837.png">). Always `False` on Catalina. |

**Visuals**:
| Parameter | Value | Description |
| ------------- | ------------- |------------- | 
| `dropdown` | False | Only applicable to items in `Header`. When set to False, item will not be displayed in dropdown menu, but will be cycled in the menu bar. |
| `alternate` | True | Marks a line as an alternative to the previous one for when the Option key (<kbd style="font-size:medium">⌥</kbd>) is pressed in the dropdown.|
| `image` | Image encoded in Base64, `light_image,dark_image` | Sets an image for item. If only one image is provided, it is used for both light and dark appearance.|
| `templateImage` | Image encoded in Base64| Same as `image`, but the image is a template image. Template images consist of black and clear colors (and an alpha channel). Template images are not intended to be used as standalone images and are usually mixed with other content to create the desired final appearance.|
| `sfimage` | SFSymbol name| Sets an image for item from [SF Symbol](https://developer.apple.com/sf-symbols/). Only available on Big Sur and above.|
| `sfconfig` | SFSymbol configuration| Configures [Rendering Mode](https://developer.apple.com/design/human-interface-guidelines/sf-symbols#Rendering-modes) for `sfimage`. Accepts a json encoded as base64, example json `{"renderingMode":"Palette", "colors":["red","blue"], "scale": "large", "weight": "bold"}`. Original issue #354 |
| `checked` | True | Sets a checkmark in front of the item.|
| `tooltip` | Text | Sets a tooltip for the item. |
| `badge` | Text | Sets text to be displayed in a badge to the right of the item |
| `webview` | True | Present provided href as a webview, instead of standard menu bar menu |
| `webvieww` | Number | Sets webview width in pixels |
| `webviewh` | Number | Sets webview height in pixels |

**Actions**:
| Parameter | Value | Description |
| ------------- | ------------- |------------- | 
| `refresh` | True | Plugin Script will be executed on item click |
| `href` | Absolute URL | Sets an URL to open when item clicked |
| `bash` | Absolute file path | Executable script to run in Shell |
| `terminal` | False | `bash` script will be run in the background, instead of launching the Terminal |
| `params` | `param0=`,`param1=`,`param10=`... | Parameters for `bash` script |
| `stdin` | Text | Text to pass back into a streamable plugin on item clicked |
| `shortcut` | CMD+OPTION+T | Hotkey assigned to item. If item is in header, hotkey will show the menu, or run the title's own action (e.g. `href`, `bash` or `refresh`) when it has one; otherwise, hotkey will launch associated action. |

### Environment Variables

When running a plugin, SwiftBar sets the following environment variables:
| Variable | Value |
| -------- | ----- |
| `SWIFTBAR` | `1` |
| `SWIFTBAR_VERSION` | The running SwiftBar version number (in `x.y.z` format) |
| `SWIFTBAR_BUILD` | The running SwiftBar build number (`CFBundleVersion`) |
| `SWIFTBAR_PLUGINS_PATH` | The path to the `Plugin Folder` |
| `SWIFTBAR_PLUGIN_PATH` | The path to the running plugin |
| `SWIFTBAR_PLUGIN_CACHE_PATH` | The cache to data folder, individual per plugin |
| `SWIFTBAR_PLUGIN_DATA_PATH` | The path to data folder, individual per plugin |
| `SWIFTBAR_PLUGIN_REFRESH_REASON` | Plugin refresh reason\trigger | 
| `SWIFTBAR_LAUNCH_TIME` | SwiftBar launch date and time, ISO8601 |
| `OS_APPEARANCE` | Current macOS appearance (`Light` or `Dark`) |
| `OS_VERSION_MAJOR` | The first part of the macOS version (e.g., `11` for macOS 11.0.1) |
| `OS_VERSION_MINOR` | The second part of the macOS version (e.g., `0` for macOS 11.0.1) |
| `OS_VERSION_PATCH` | The third part of the macOS version (e.g., `1` for macOS 11.0.1) |
| `OS_LAST_SLEEP_TIME` | Last OS sleep date and time, ISO8601. Empty if OS didn't sleep since SwiftBar launch. |
| `OS_LAST_WAKE_TIME` | Last OS wake from sleep date and time, ISO8601. Empty if OS didn't sleep since SwiftBar launch. |

### Script Metadata

It is recommended to include metadata in plugin script. Metadata is used in the About Plugin screen in SwiftBar. 
SwiftBar adopts metadata format suggested by BitBar\xbar:
```
# <xbar.title>Title goes here</xbar.title>
# <xbar.version>v1.0</xbar.version>
# <xbar.author>Your Name</xbar.author>
# <xbar.author.github>your-github-username</xbar.author.github>
# <xbar.desc>Short description of what your plugin does.</xbar.desc>
# <xbar.image>http://www.hosted-somewhere/pluginimage</xbar.image>
# <xbar.dependencies>python,ruby,node</xbar.dependencies>
# <xbar.abouturl>http://url-to-about.com/</xbar.abouturl>
# <xbar.droptypes>Supported UTI's for dropping things on menu bar</xbar.droptypes>
```

#### Hiding default items

SwiftBar supports these optional metadata flags to hide default menu items:
```
# <swiftbar.hideAbout>true</swiftbar.hideAbout>
# <swiftbar.hideRunInTerminal>true</swiftbar.hideRunInTerminal>
# <swiftbar.hideLastUpdated>true</swiftbar.hideLastUpdated>
# <swiftbar.hideDisablePlugin>true</swiftbar.hideDisablePlugin>
# <swiftbar.hideSwiftBar>true</swiftbar.hideSwiftBar>
```

Option+Click will show all items:
![SwiftBar](https://user-images.githubusercontent.com/222100/101261866-267e2780-3708-11eb-9042-a57ad0ac6c78.gif)

#### Refresh schedule

A special tag can be used as an alternative to refresh interval defined in plugin's [name](#plugin-naming), value adopts Cron syntax:

```
<swiftbar.schedule>01,16,31,46 * * * *</swiftbar.schedule>
```

You can configure multiple schedules, using the sepparator `|`:

```
<swiftbar.schedule>1 * * * *|2 * * * *</swiftbar.schedule>
```

Schedules use your Mac's current time zone. Lists (`1,15`), ranges (`mon-fri`), steps (`*/5`), month and weekday names, and `0` or `7` for Sunday are supported. An optional sixth field at the start sets the seconds. When both the day of month and the day of week are set, either one is enough for the plugin to run.


#### Other Parameters

* `<swiftbar.refreshOnOpen>true</swiftbar.refreshOnOpen>` - refreshes plugin on click, before presenting the menu
* `<swiftbar.collapseOnClose>true</swiftbar.collapseOnClose>` - collapses all `fold=true` sections when the menu closes, so the menu always opens compact; by default fold sections remember their expanded state
* `<swiftbar.runInBash>false</swiftbar.runInBash>` - doesn't wrap plugins in Bash when running
* `<swiftbar.type>streamable</swiftbar.type>` - mark plugin as Streamable
* `<swiftbar.environment>[var1=default value, var2=default value, ... ]</swiftbar.environment>` - this variables will be passed in plugin's environment, in later release SwiftBar will provide a UI to change values for these variables.
* `<swiftbar.timeout>30</swiftbar.timeout>` - stops a Standard plugin that runs longer than this number of seconds and shows an error; the plugin runs again on its next refresh. By default there is no limit
* `<swiftbar.refreshParams>name1,name2</swiftbar.refreshParams>` - parameters the plugin accepts from `refreshplugin` URLs, see [below](#parameters-of-refreshplugin)
* `<swiftbar.persistentWebView>true</swiftbar.persistentWebView>` - makes WebView persistent, so it doesn't reload on each menu bar click

#### Metadata for Binary Plugins

For binary plugins metadata can be added as an extended file attribute:

`xattr -w "com.ameba.SwiftBar" "$(cat metadata.txt | base64)" <plugin_file>`

## Plugin Types
### Standard (default)

For Standard type of plugins, SwiftBar expects that plugin execution is finite, i.e., plugin runs and exits with output to stdout:

- exit with code 0 and non-empty stdout - menu bar is built from the output
- exit with code 0 and empty stdout - nothing in the menu bar
- exit with code 1 - error shown in the menu bar

SwiftBar doesn't wait for commands that the script leaves running in the background, and shows only the output received by the time the script exits. When a plugin is refreshed, disabled, or SwiftBar quits while the script is still running, SwiftBar sends `SIGTERM` to the script and the commands it started, followed by `SIGKILL` if it is still running a second later.

Optionally, a standard plugin can be run on a repeatable schedule, configured in the plugin's file name or `schedule` metadata property.

### Shortcuts

This plugin type is aimed for people who want to use Shortcuts app to create menu bar items. The Plugin API is pretty much the same as Standard. Create a Shortcut that outputs text in the required format, select this Shortcut in the Shortcuts Plugin section of SwiftBar's Settings, and you are good to go.

For Shortcuts plugins, SwiftBar provides a handy UI to configure refresh schedule.

Example Shortcuts:
* [SwiftBar: Unsplash Example](https://www.icloud.com/shortcuts/3e66b6012aae4cb68290143590eca5b1)
* [SwiftBar: Fake Weather Example](https://www.icloud.com/shortcuts/bd6b1db2c5ef4a078bd2a9a4f3e0ec09)

### Ephemeral 

Ephemeral plugins create menu bar items on demand by running SwiftBar's Shortcut action or calling a URL scheme. The Plugin API is pretty much the same as Standard.

Here are the parameters for the URL scheme:

- name - this is the plugin name, should be unique
- content - this is the markup you want SwiftBar to render
- exitafter - this is optional parameter forces plugin to exit after a period of time, set in seconds.. Defaults to 0, which means "don't exit".

Any web page or app can open a URL, so content set through the URL scheme is not trusted:

- before SwiftBar runs a `bash` or `stdin` command from it, SwiftBar shows the exact command and asks for your consent. You can run it once or always allow this exact command
- its `shortcut` parameters do not register global hotkeys

Plugins set through the Shortcuts Action don't have these limits.

Shortcuts Action is pretty self-explanatory.

This plugin type is best used for notifications or other temporary menu bar items.

### Streamable

Swiftbar launches a separate process for each Streamable plugin, which runs indefinitely until SwiftBar is closed or a failure.
You should use Streamable plugins only when dealing with a stream of incoming events; an example could be financial market info read from a websocket or CPU load information for a remote computer.

To let SwiftBar know when to update the menu bar item, Streamable plugins must use a special line separator `~~~`. SwiftBar will reset the menu item on each occurrence of this separator. 

In the example below, SwiftBar will show "Test 1" in the menu bar for 3 seconds, then nothing for 5 seconds, and "Test 2" indefinitely.

```
#!/bin/bash
#<swiftbar.type>streamable</swiftbar.type>

echo "Test 1"
echo "---"
echo "Test 2"
echo "Test 3"
sleep 3
echo "~~~"
sleep 5
echo "~~~"
echo "Test 2"
```

You can mark a plugin as streamable with a special metadata property `<swiftbar.type>streamable</swiftbar.type>`

## URL Scheme

Some notes:

* Instead of the plugin [name](#plugin-naming), you can (and probably should) use the plugin file name. This considered a unique plugin ID, whereas `name` can be the same between multiple plugins. If your plugin's filepath is `~/Documents/SwiftBar/myplugin.1m.sh`, then the name is `myplugin` and the ID `myplugin.1m.sh`
* When using `open(1)` to trigger scheme URLs, use `-g` to prevent the command from stealing focus from your active app.

| Endpoint | Parameter | Description | Example |
| ------------- | ------------- |------------- | ------------- | 
| refreshallplugins | none | Force refresh all loaded plugins | `swiftbar://refreshallplugins` |
| refreshplugin | `name` or `plugin` plugin [name](#plugin-naming) | Force refresh plugin by name. If provided, additional URL parameters are exposed as ENV variables to the plugin, see [below](#parameters-of-refreshplugin) | `swiftbar://refreshplugin?name=myplugin` |
| refreshplugin | `index` plugin index in menubar, starting from `0` on the left. Only visible plugins count | Force refresh plugin by its position in menubar. Additional URL parameters work as with `name` | `swiftbar://refreshplugin?index=1` |
| enableplugin | `name` or `plugin` plugin [name](#plugin-naming) | Enable plugin by name | `swiftbar://enableplugin?name=myplugin` |
| disableplugin | `name` or `plugin` plugin [name](#plugin-naming) | Disable plugin by name | `swiftbar://disableplugin?name=myplugin` |
| toggleplugin | `name` or `plugin` plugin [name](#plugin-naming) | Toggle(enable\disable) plugin by name | `swiftbar://toggleplugin?name=myplugin` |
| addplugin | `src` source URL to plugin file, `https` only and without a user name or password | Add plugin to Swiftbar from URL. SwiftBar shows the URL and asks for confirmation first | `swiftbar://addplugin?src=https://example.com/coolplugin.5m.sh` |
| notify | `name` or `plugin` plugin [name](#plugin-naming). Notification fields: `title`, `subtitle`, `body`. `href` to open an URL on click (including custom URL schemes, but not `file`). `silent=true` to disable sound. `bash`, `param1`…, `terminal` and `refresh` to run a command on click, after your consent. In `title`, `subtitle` and `body` a `+` is a space, use `%2B` for a plus sign | Show notification | `swiftbar://notify?plugin=MyPlugin&title=title&subtitle=subtitle&body=body&silent=true` |
| setephemeralplugin | `name` plugin name, should be unique. `content` - plugin content, where `href` can't open `file` URLs and commands need your consent, `exitafter` - optionally set the lifetime of the menubar in seconds | Creates an Ephemeral Plugin. To remove existing Ephemeral Plugin set it's content to an empty string `""` | `swiftbar://setephemeralplugin?name=ephemeral&content=hi` |

### Parameters of refreshplugin

SwiftBar passes additional parameters of `refreshplugin` to that one run of the plugin as ENV variables. Any web page can open such a URL, so a plugin should list the parameters it accepts:

`# <swiftbar.refreshParams>MYPLUGIN_CITY,MYPLUGIN_UNIT</swiftbar.refreshParams>`

SwiftBar passes listed parameters without asking. Treat their values as untrusted: quote them, and never use them in shell arithmetic such as `$((MYPLUGIN_COUNT + 1))`, which can run commands from the value.

SwiftBar asks before it passes a parameter the plugin does not list, and shows its name and value. Always Allow remembers the exact name and value for this plugin, so another value asks again. List the parameters whose values vary. If you cancel, the plugin refreshes without these values. SwiftBar ignores and logs a parameter, without asking, if its name:

* is not a valid variable name: letters, digits and `_`, not starting with a digit
* is `name`, `plugin` or `index`
* already exists in the environment of SwiftBar, or is one of SwiftBar's own variables
* is declared by the plugin through `swiftbar.environment` or `xbar.var`. A URL can add variables, but not replace them
* controls a shell, an interpreter or the loader, for example `PATH`, `BASH_ENV`, `IFS`, `DYLD_*`, `PYTHON*`, `NODE_*`, `RUBY*`, `PERL*`, `EDITOR` or `*_OPTIONS`
* belongs to a common tool, for example `GIT_*`, `SSH_*`, `CURL_*` or `DOCKER_*`, unless the plugin lists it
* is not listed and does not appear in the plugin. The exact name, in the same case, has to be a whole word in the plugin file or, for a packaged plugin, in one of the files of the package. SwiftBar searches up to 32 MB and 2000 files, and does not follow symlinks inside a package

Upper and lower case make no difference for reserved names. A prefix of your own, as in `MYPLUGIN_CITY`, avoids collisions.

### Commands and values from URLs

When you choose Always Allow for a command that came from a `notify` or `setephemeralplugin` URL, SwiftBar remembers this exact command with its arguments. To forget all allowed commands and `refreshplugin` parameters, use the reset button in Preferences → Advanced.

Commands from these URLs that run in a terminal (`terminal` is not `false`) can't contain control characters, including tabs and line breaks. SwiftBar ignores and logs them.

A `setephemeralplugin` URL is ignored if `name` is the ID, name or file name of an installed plugin, in upper or lower case. Other URLs look for an installed plugin first, and for an Ephemeral Plugin only if there is none.

## Preferences aka 'defaults'

List of preferences that are not exposed in SwiftBar UI:
* `defaults write com.ameba.SwiftBar StealthMode -bool YES` - hides SwiftBar menu item when all plugins are disabled 
* `defaults write com.ameba.SwiftBar DisableBashWrapper -bool YES` - doesn't wrap plugins in Bash when running
* `defaults write com.ameba.SwiftBar MakePluginExecutable -bool NO` - disables auto `chmod +x` all files in Plugin Directory
* `defaults write com.ameba.SwiftBar PluginDeveloperMode -bool YES` - enables editing in Preferences -> Plugins
* `defaults write com.ameba.Swiftbar PluginDebugMode -bool YES` - enables Plugin Debug View
* `defaults write com.ameba.SwiftBar StreamablePluginDebugOutput -bool YES` - enables debug output for Streamable plugins, Swiftbar will expose the stream data in Console.App

## Logs and Error

If plugin fails to run SwiftBar will show ⚠️ in the menu bar, you can see details by clicking on Error in dropdown menu.
Use macOS `Console.app` to view SwiftBar logs.

## Acknowledgements

SwiftBar uses these open source libraries:
* [HotKey](https://github.com/soffes/HotKey)
* [LaunchAtLogin](https://github.com/sindresorhus/LaunchAtLogin)
* [Preferences](https://github.com/sindresorhus/Preferences)
* [Sparkle](https://github.com/sparkle-project/Sparkle)
* [SwiftCron](https://github.com/MihaelIsaev/SwifCron)

To freeze and secure dependencies these libraries are forked to SwiftBar organization.

## Translation/Localization
SwiftBar can be translated [here](https://github.com/swiftbar/SwiftBar/tree/main/SwiftBar/Resources/Localization).

## More Apps

If you enjoy SwiftBar you may like these as well:
* [SwiftKey](https://github.com/amebalabs/swiftkey) - Hackable launcher for macOS 
* [TRex](https://github.com/amebalabs/TRex) - Easy to use text extraction tool for macOS
* [Esse](https://github.com/amebalabs/Esse) - Swiss army knife of text transformation for iOS and macOS

