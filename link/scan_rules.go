package main

import (
	"path"
	"strings"
)

// The rules catalog: what happens to each place in a home folder. It is data only.
// Unit rules name the top-level items the map lists (each child of ~, ~/Library,
// Application Support, Containers, Group Containers, CloudStorage and ~/.config);
// part rules name folders inside an item that are handled differently from the rest
// of it (node_modules inside a project, a cache inside an app's data).
//
// Patterns are relative to the home folder and use "/". A segment may use * ? and
// [..] as in path.Match, and "**" stands for any number of segments. The first rule
// that matches wins, so specific rules come before general ones.

type Label string

const (
	Move    Label = "move"    // copied to the new Mac
	Rebuild Label = "rebuild" // made again on the new Mac (installed, downloaded)
	Cloud   Label = "cloud"   // already in a cloud; the new Mac downloads it
	Leave   Label = "leave"   // not needed on the new Mac
	Ask     Label = "ask"     // the user decides
)

var labels = []Label{Move, Rebuild, Cloud, Leave, Ask}

const (
	kindFiles    = "files"
	kindCode     = "code"
	kindSettings = "settings"
	kindKeys     = "keys"
	kindAgents   = "agents"
	kindAppData  = "app-data"
	kindApple    = "apple"
	kindBrowser  = "browser"
	kindMail     = "mail"
	kindDev      = "dev"
	kindVM       = "vm"
	kindCloud    = "cloud"
	kindCache    = "cache"
	kindSystem   = "system"
	kindApps     = "apps"
	kindOther    = "other"
)

var kindNames = map[string]string{
	kindFiles:    "your files",
	kindCode:     "code",
	kindSettings: "settings",
	kindKeys:     "keys and sign-ins",
	kindAgents:   "coding agents",
	kindAppData:  "app data",
	kindApple:    "Apple apps",
	kindBrowser:  "browsers",
	kindMail:     "mail and messages",
	kindDev:      "developer tools",
	kindVM:       "virtual machines",
	kindCloud:    "cloud",
	kindCache:    "caches",
	kindSystem:   "macOS",
	kindApps:     "apps",
	kindOther:    "not recognised",
}

type rule struct {
	ID      string
	Path    string // pattern, see above
	When    string // "", "sibling:NAME" or "child:NAME": that name must exist beside / inside it
	File    bool   // part rules: match files instead of folders
	Label   Label
	Kind    string
	Why     string
	NoWalk  bool // never open it (cloud folders: listing one can start a download)
	Unknown bool // a catch-all: the item is shown as "not recognised yet"
	Last    bool // only when nothing else fits: a part rule that matches the item comes first

	segs []string
	ord  int // position in the catalog, so the first match wins
}

func (r *rule) matches(rel string) bool {
	return matchSegs(r.segs, strings.Split(rel, "/"))
}

func matchSegs(ps, ss []string) bool {
	for len(ps) > 0 {
		if ps[0] == "**" {
			for i := 0; i <= len(ss); i++ {
				if matchSegs(ps[1:], ss[i:]) {
					return true
				}
			}
			return false
		}
		if len(ss) == 0 {
			return false
		}
		if ok, err := path.Match(ps[0], ss[0]); err != nil || !ok {
			return false
		}
		ps, ss = ps[1:], ss[1:]
	}
	return len(ss) == 0
}

const (
	whyKeys      = "keys and sign-ins: moved, encrypted"
	whyAgent     = "coding agent: select skills, commands and instructions, not the whole profile"
	whyShell     = "shell settings: moved"
	whySettings  = "settings: moved"
	whyMacOS     = "macOS keeps its own working data here: made again on the new Mac"
	whyAppCache  = "an app's cache: made again"
	whyBuild     = "build output: made again the next time you build"
	whyHistory   = "a tool's command history: left behind, like shell history, because it can hold passwords"
	whyCode      = "code: moved with its git history; dependency folders inside are made again"
	whyBrowser   = "browser profile: select bookmark files; use browser sync for other data"
	whyEditor    = "an editor's settings, history and open workspaces"
	whyExtension = "editor extensions: installed again from the list"
	whyOldCloud  = "looks like a folder of an older cloud app: if that app still syncs it, skip it; if not, its files may exist only on this Mac"
	whyVM        = "a virtual machine: large; copy it, or skip it and make it again"
	whyUnknown   = "not recognised yet: moved as it is"
	whyLeftover  = "left over from OneDrive moving this folder into the cloud: look inside for files that exist only here"
)

// containers are the folders whose children are listed as separate items.
var containers = map[string]bool{
	"": true, "Library": true, "Library/Application Support": true, "Library/Containers": true,
	"Library/Group Containers": true, "Library/CloudStorage": true, ".config": true,
}

var unitRules = compileRules([]rule{
	{ID: "ds-store", Path: "**/.DS_Store", Label: Leave, Kind: kindSystem, Why: "Finder's view settings for a folder: made again"},
	{ID: "localized", Path: "**/.localized", Label: Leave, Kind: kindSystem, Why: "Finder's file for a folder's name: made again"},
	{ID: "trash", Path: ".Trash", Label: Leave, Kind: kindSystem, Why: "the Trash"},
	{ID: "cfuser", Path: ".CFUserTextEncoding", Label: Leave, Kind: kindSystem, Why: "macOS makes it for every user"},

	// Cloud folders are never opened. Library/CloudStorage/* is refined by the scanner:
	// a folder its app no longer syncs is local data, not cloud.
	{ID: "icloud-drive", Path: "Library/Mobile Documents", Label: Cloud, Kind: kindCloud, NoWalk: true, Why: "iCloud Drive manages this folder; check uploads in Finder"},
	{ID: "cloud-storage", Path: "Library/CloudStorage/*", Label: Cloud, Kind: kindCloud, NoWalk: true, Why: "a cloud folder: the new Mac downloads it after you sign in"},
	{ID: "icloud-archive", Path: "iCloud Drive (Archive)*", Label: Move, Kind: kindFiles, Why: "a copy macOS kept when iCloud Drive was turned off: moved"},
	{ID: "dropbox", Path: "Dropbox", Label: Ask, Kind: kindCloud, Why: whyOldCloud},
	{ID: "dropbox-team", Path: "Dropbox (*)", Label: Ask, Kind: kindCloud, Why: whyOldCloud},
	{ID: "google-drive", Path: "Google Drive*", Label: Ask, Kind: kindCloud, Why: whyOldCloud},
	{ID: "onedrive", Path: "OneDrive*", Label: Ask, Kind: kindCloud, Why: whyOldCloud},
	{ID: "onedrive-leftover", Path: ".{Desktop,Documents,Pictures} OneDrive*", Label: Ask, Kind: kindFiles, Why: whyLeftover},
	{ID: "box", Path: "Box", Label: Ask, Kind: kindCloud, Why: whyOldCloud},
	{ID: "box-sync", Path: "Box Sync", Label: Ask, Kind: kindCloud, Why: whyOldCloud},
	{ID: "pcloud", Path: "pCloud Drive", Label: Ask, Kind: kindCloud, Why: whyOldCloud},
	{ID: "nextcloud", Path: "Nextcloud", Label: Ask, Kind: kindCloud, Why: whyOldCloud},
	{ID: "owncloud", Path: "ownCloud", Label: Ask, Kind: kindCloud, Why: whyOldCloud},
	{ID: "creative-cloud", Path: "Creative Cloud Files*", Label: Ask, Kind: kindCloud, Why: whyOldCloud},
	{ID: "mega", Path: "MEGA", Label: Ask, Kind: kindCloud, Why: whyOldCloud},

	// Your files.
	{ID: "home-files", Path: "{Desktop,Documents,Downloads,Movies,Music,Pictures,Public,Sites}", Label: Move, Kind: kindFiles, Why: "your files: moved"},
	{ID: "code", Path: "{code,Code,src,dev,Dev,Developer,projects,Projects,work,Work,repos,Repos,git,Git,GitHub,github,workspace,Workspace,workspaces}", Label: Move, Kind: kindCode, Why: whyCode},
	{ID: "user-apps", Path: "Applications", Label: Move, Kind: kindApps, Why: "apps installed only for you: see the apps list"},
	{ID: "vm-folders", Path: "{Parallels,Virtual Machines.localized,VirtualBox VMs}", Label: Ask, Kind: kindVM, Why: whyVM},

	// Keys and sign-ins.
	{ID: "keys", Path: "{.ssh,.gnupg,.gnupg_pre_2.1,.aws,.azure,.kube,.docker,.password-store,.terraform.d,.aspnet,.azureauth,.oci,.cf,.pulumi,.fly,.supabase,.wrangler}", Label: Move, Kind: kindKeys, Why: whyKeys},
	{ID: "key-files", Path: "{.netrc,.npmrc,.git-credentials,.pypirc,.terraformrc,.vault-token,.boto,.pgpass,.my.cnf,.s3cfg,.yarnrc,.yarnrc.yml}", Label: Move, Kind: kindKeys, Why: whyKeys},
	{ID: "token-files", Path: ".*token*", Label: Move, Kind: kindKeys, Why: "looks like a saved sign-in token: moved, encrypted"},

	// Coding agents.
	{ID: "agents", Path: "{.copilot*,.github-copilot*,.agents,.agency,.claude*,.codex,.gemini,.cursor*,.windsurf,.codeium,.continue,.kiro,.aider*,.goose,.junie,.factory,.antigravity*,.opencode,.amp,.roo,.cline,.bmad,.mcp*,.tabnine,.augment,.qwen,.zencoder,.trae*,.openhands}", Label: Move, Kind: kindAgents, Why: whyAgent},
	{ID: "config-agents", Path: ".config/{github-copilot,opencode,goose,amp,claude*,crush}", Label: Move, Kind: kindAgents, Why: whyAgent},
	{ID: "config-keys", Path: ".config/{gh,gcloud,hub,op,doctl,heroku}", Label: Move, Kind: kindKeys, Why: whyKeys},

	// Shell and tool settings.
	{ID: "shell", Path: "{.zshrc,.zprofile,.zshenv,.zlogin,.zlogout,.bashrc,.bash_profile,.bash_logout,.profile,.inputrc,.hushlogin,.p10k.zsh,.oh-my-zsh,.zsh,.zplug,.zinit,.zim,.zimrc,.fzf.zsh,.fzf.bash,.iterm2,.iterm2_shell_integration.*}", Label: Move, Kind: kindSettings, Why: whyShell},
	{ID: "zsh-cache", Path: ".zcompdump*", Label: Leave, Kind: kindCache, Why: "zsh's list of completions: made again when zsh starts"},
	{ID: "shell-history", Path: "{.zsh_history,.bash_history,.zhistory,.histfile,.sh_history}", Label: Ask, Kind: kindSettings, Why: "shell history: handy, but it often holds pasted passwords and tokens"},
	{ID: "shell-sessions", Path: "{.zsh_sessions,.bash_sessions}", Label: Leave, Kind: kindSystem, Why: "Terminal's saved windows: made again"},
	{ID: "tool-history", Path: "{.lesshst,.viminfo,.python_history,.node_repl_history,.sqlite_history,.psql_history,.mysql_history,.irb_history,.rediscli_history,.Rhistory,.wget-hsts,.scala_history}", Label: Leave, Kind: kindSettings, Why: whyHistory},
	{ID: "shell-backups", Path: "{.zshrc,.zprofile,.zshenv,.zlogin,.bashrc,.bash_profile,.profile}.*", Label: Move, Kind: kindSettings, Why: "an older copy of shell settings: moved"},
	{ID: "git-settings", Path: "{.gitconfig,.gitignore_global,.gitignore,.gitattributes,.git-templates,.gitmessage}", Label: Move, Kind: kindSettings, Why: "git settings: moved"},
	{ID: "editor-settings", Path: "{.vimrc,.vim,.gvimrc,.ideavimrc,.tmux.conf,.tmux,.editorconfig,.wgetrc,.curlrc,.screenrc,.nanorc,.emacs,.emacs.d,.spacemacs,.terminfo,.warp,.idlerc,.cups,.ripgreprc,.tigrc,.psqlrc,.sqliterc,.irbrc,.pryrc,.npm-init.js,.condarc,.wezterm.lua,.alacritty.toml,.hammerspoon,.skhdrc,.yabairc}", Label: Move, Kind: kindSettings, Why: whySettings},
	{ID: "local", Path: ".local", Label: Move, Kind: kindSettings, Why: "tools' settings and data kept in ~/.local: moved"},
	{ID: "config", Path: ".config/*", Label: Move, Kind: kindSettings, Why: "a tool's settings: moved"},

	// Developer tools. Their big downloadable parts are part rules below.
	{ID: "editors-home", Path: "{.vscode*,.jetbrains,.fleet,.atom,.zed}", Label: Move, Kind: kindDev, Why: whyEditor},
	{ID: "toolchains", Path: "{.cargo,.rustup,.nvm,.pyenv,.rbenv,.sdkman,.asdf,.volta,.bun,.deno,.gradle,.m2,.nuget,.android,.bundle,.conan2,.vagrant.d,.ollama,.lmstudio,.gem,go}", Label: Move, Kind: kindDev, Why: "a developer tool's settings: moved; its downloads and installed versions are made again"},
	{ID: "conda", Path: "{miniconda3,anaconda3,miniforge3,mambaforge,.conda}", Label: Move, Kind: kindDev, Why: "conda and its environments: moved; package downloads are left behind"},
	{ID: "dotnet", Path: ".dotnet", Label: Rebuild, Kind: kindDev, Why: "the .NET SDK and tools: installed again"},
	{ID: "dev-caches", Path: "{.npm,.pnpm-store,.yarn,.cache,.electron-gyp,.node-gyp,.pub-cache,.cocoapods,.swiftpm,.hex,.mix,.stack,.cabal,.ivy2,.sbt,.coursier,.tldr,.lemminx,.templateengine,.ServiceHub,.net,.azcopy,.dartServer,.dart-tool,.pylint.d,.thumbnails}", Label: Leave, Kind: kindCache, Why: "a download cache: tools fill it again when needed"},
	{ID: "vm-tools", Path: "{.orbstack,.colima,.lima,.minikube,.multipass}", Label: Ask, Kind: kindVM, Why: whyVM},

	// Library: macOS's own working data.
	{ID: "caches", Path: "Library/Caches", Label: Leave, Kind: kindCache, Why: "caches: apps make them again"},
	{ID: "logs", Path: "Library/Logs", Label: Leave, Kind: kindSystem, Why: "logs: not needed on the new Mac"},
	{ID: "spotlight", Path: "Library/Metadata", Label: Leave, Kind: kindSystem, Why: "Spotlight's index: made again"},
	{ID: "saved-state", Path: "Library/Saved Application State", Label: Leave, Kind: kindSystem, Why: "the windows apps had open: made again"},
	{ID: "identity", Path: "Library/IdentityServices", Label: Leave, Kind: kindSystem, Why: "this Mac's identity for Messages and FaceTime: made again when you sign in"},
	{ID: "accounts", Path: "Library/Accounts", Label: Leave, Kind: kindKeys, Why: "Internet Accounts: tied to this Mac; sign in again in System Settings"},
	{ID: "http-storages", Path: "Library/HTTPStorages", Label: Leave, Kind: kindCache, Why: "apps' web caches: made again"},
	{ID: "macos-data", Path: "Library/{Biome,IntelligencePlatform,Trial,DuetExpertCenter,Suggestions,PersonalizationPortrait,LanguageModeling,MediaAnalysis,PrivateCloudCompute,UnifiedAssetFramework,ContainerManager,FrontBoard,Staging,DES,DataDeliveryServices,StatusKit,ResponseKit,AppleMediaServices,Daemon Containers,SafariSafeBrowsing,SafariSandboxBroker,CoreFollowUp,Assistant,Assistants,homeenergyd,studentd,Photos,Fonts (Removed),CallServices,DataAccess,DoNotDisturb,LockdownMode,Sharing,SyncedPreferences,Intents,Printers,GameKit,com.apple.*}", Label: Leave, Kind: kindSystem, Why: whyMacOS},
	{ID: "crash-reports", Path: "Library/*Crashes", Label: Leave, Kind: kindSystem, Why: "crash reports: not needed on the new Mac"},

	// Library: yours.
	{ID: "keychains", Path: "Library/Keychains", Label: Leave, Kind: kindKeys, Why: "use iCloud Keychain or Apple Migration Assistant; ask IT to reissue managed identities"},
	{ID: "preferences", Path: "Library/Preferences", Label: Move, Kind: kindSettings, Why: "app and macOS settings: moved"},
	{ID: "launch-agents", Path: "Library/LaunchAgents", Label: Move, Kind: kindSettings, Why: "things that start when you log in: moved"},
	{ID: "fonts", Path: "Library/Fonts", Label: Move, Kind: kindSettings, Why: "fonts you installed: moved"},
	{ID: "mac-custom", Path: "Library/{Spelling,Keyboard,Keyboard Layouts,Input Methods,KeyboardServices,ColorPickers,ColorSync,Colors,Compositions,FontCollections,Favorites,PreferencePanes,Screen Savers,Services,Sounds,Audio,Internet Plug-Ins,Application Scripts,Workflows,Scripts,Dictionaries,QuickLook,Widgets,Accessibility,Spotlight,Filters,PDF Services}", Label: Move, Kind: kindSettings, Why: "your macOS additions and customizations (dictionary words, keyboards, colors, sounds, plug-ins): moved"},
	{ID: "apple-app-library", Path: "Library/{Shortcuts,Passes,Stickers,Maps,News,Weather,Finance,FinanceBackup,iTunes,HomeKit,Translation,ScreenRecordings,WebKit}", Label: Move, Kind: kindApple, Why: "data macOS and Apple apps keep for you: moved, like Migration Assistant does"},
	{ID: "autosave", Path: "Library/Autosave Information", Label: Move, Kind: kindFiles, Why: "unsaved documents apps are keeping for you: moved"},
	{ID: "mail", Path: "Library/{Mail,Messages}", Label: Move, Kind: kindMail, Why: "mail and messages kept on this Mac: moved (mail on a server downloads again)"},
	{ID: "safari", Path: "Library/{Safari,Cookies}", Label: Move, Kind: kindBrowser, Why: whyBrowser},
	{ID: "apple-pim", Path: "Library/{Calendars,Reminders,Contacts}", Label: Move, Kind: kindApple, Why: "calendars, reminders and contacts kept on this Mac: moved"},
	{ID: "developer", Path: "Library/Developer", Label: Move, Kind: kindDev, Why: "Xcode's settings, archives and simulators"},
	{ID: "android-sdk", Path: "Library/Android", Label: Rebuild, Kind: kindDev, Why: "the Android SDK: install it again with Android Studio"},
	{ID: "pip-user", Path: "Library/Python", Label: Rebuild, Kind: kindDev, Why: "Python packages installed with pip --user: installed again"},
	{ID: "pnpm", Path: "Library/pnpm", Label: Rebuild, Kind: kindDev, Why: "pnpm and its global packages: installed again"},

	// Library: app data.
	{ID: "iphone-backups", Path: "Library/Application Support/MobileSync", Label: Ask, Kind: kindFiles, Why: "iPhone and iPad backups: large; skip them if your devices back up to iCloud"},
	{ID: "clouddocs", Path: "Library/Application Support/{CloudDocs,FileProvider,Knowledge,com.apple.TCC,com.apple.backgroundtaskmanagementagent}", Label: Leave, Kind: kindSystem, Why: whyMacOS},
	{ID: "finder-sidebar", Path: "Library/Application Support/com.apple.sharedfilelist", Label: Move, Kind: kindSettings, Why: "Finder's sidebar and recent items: moved"},
	{ID: "browsers", Path: "Library/Application Support/{Google,Firefox,Microsoft Edge,BraveSoftware,Arc,Vivaldi,com.operasoftware.Opera,Chromium,Zen}", Label: Move, Kind: kindBrowser, Why: whyBrowser},
	{ID: "editors", Path: "Library/Application Support/{Code,Code - Insiders,Cursor,Windsurf,Kiro,Antigravity,Zed,VSCodium,JetBrains,Sublime Text,Nova}", Label: Move, Kind: kindDev, Why: whyEditor},
	{ID: "app-support", Path: "Library/Application Support/*", Label: Move, Kind: kindAppData, Why: "app data: review selectable folders below"},
	{ID: "docker-disk", Path: "Library/Containers/com.docker.docker", Label: Ask, Kind: kindVM, Why: "Docker's disk: images, containers and volumes (volumes can hold databases); copy it, or skip it and pull images again"},
	{ID: "utm", Path: "Library/Containers/com.utmapp.UTM", Label: Ask, Kind: kindVM, Why: whyVM},
	{ID: "apple-containers", Path: "Library/Containers/com.apple.*", Label: Move, Kind: kindApple, Why: "an Apple app's data: moved, like Migration Assistant does"},
	{ID: "containers", Path: "Library/Containers/*", Label: Move, Kind: kindAppData, Why: "sandboxed app data: review selectable folders below"},
	{ID: "orbstack", Path: "Library/Group Containers/*.dev.orbstack", Label: Ask, Kind: kindVM, Why: whyVM},
	{ID: "apple-groups", Path: "Library/Group Containers/{group.com.apple.*,*.com.apple.*,com.apple.*}", Label: Move, Kind: kindApple, Why: "data Apple apps share: moved, like Migration Assistant does"},
	{ID: "group-containers", Path: "Library/Group Containers/*", Label: Move, Kind: kindAppData, Why: "data an app family shares: moved"},

	// Everything else is moved and shown, so nothing is dropped without a reason.
	{ID: "library-other", Path: "Library/*", Last: true, Label: Move, Kind: kindAppData, Why: "an app's folder: moved"},
	{ID: "dot-other", Path: ".*", Last: true, Label: Move, Kind: kindOther, Why: whyUnknown, Unknown: true},
	{ID: "home-other", Path: "*", Last: true, Label: Move, Kind: kindFiles, Why: "local item in your home folder"},
})

var partRules = compileRules([]rule{
	// Project dependencies and build output, anywhere.
	{ID: "node-modules", Path: "**/node_modules", When: "sibling:package.json", Label: Rebuild, Kind: kindDev, Why: "node_modules: installed again from package.json"},
	{ID: "python-venv", Path: "**/{.venv,venv,.virtualenv,virtualenv,env,.env}", When: "child:pyvenv.cfg", Label: Rebuild, Kind: kindDev, Why: "a Python virtual environment: made again"},
	{ID: "tox", Path: "**/.tox", Label: Rebuild, Kind: kindDev, Why: "tox environments: made again"},
	{ID: "pods", Path: "**/Pods", When: "sibling:Podfile", Label: Rebuild, Kind: kindDev, Why: "CocoaPods: installed again (pod install)"},
	{ID: "dart-tool", Path: "**/.dart_tool", Label: Rebuild, Kind: kindDev, Why: "Dart and Flutter packages: fetched again"},
	{ID: "terraform", Path: "**/.terraform", Label: Rebuild, Kind: kindDev, Why: "Terraform providers: downloaded again (terraform init)"},
	{ID: "pycache", Path: "**/{__pycache__,.pytest_cache,.mypy_cache,.ruff_cache}", Label: Leave, Kind: kindCache, Why: "Python's compiled files and caches: made again"},
	{ID: "rust-target", Path: "**/target", When: "sibling:Cargo.toml", Label: Leave, Kind: kindDev, Why: whyBuild},
	{ID: "swift-build", Path: "**/.build", When: "sibling:Package.swift", Label: Leave, Kind: kindDev, Why: whyBuild},
	{ID: "js-build", Path: "**/{.next,.nuxt,.turbo,.parcel-cache,.svelte-kit,.angular}", When: "sibling:package.json", Label: Leave, Kind: kindDev, Why: whyBuild},
	{ID: "gradle-project", Path: "**/.gradle", Label: Leave, Kind: kindDev, Why: whyBuild},
	{ID: "derived-data", Path: "**/DerivedData", Label: Leave, Kind: kindDev, Why: "Xcode's build output: made again the next time you build"},
	{ID: "zig-cache", Path: "**/{zig-cache,.zig-cache}", Label: Leave, Kind: kindDev, Why: whyBuild},

	// Big things you may not want, wherever they are.
	{ID: "photos-library", Path: "**/*.photoslibrary", Label: Ask, Kind: kindFiles, Why: "a Photos library: if iCloud Photos is on, skip it and the new Mac downloads your photos; if not, copy it"},
	{ID: "vm-bundles", Path: "**/{*.utm,*.pvm,*.vmwarevm}", Label: Ask, Kind: kindVM, Why: whyVM},

	// Inside app data.
	{ID: "container-caches", Path: "Library/{Containers,Group Containers}/*/{Data/Library/Caches,Data/Library/Logs,Data/tmp,Library/Caches,Library/Logs}", Label: Leave, Kind: kindCache, Why: whyAppCache},
	{ID: "app-caches", Path: "Library/Application Support/**/{Cache,Caches,Code Cache,GPUCache,DawnCache,DawnGraphiteCache,DawnWebGPUCache,GrShaderCache,GraphiteDawnCache,ShaderCache,CachedData,CachedExtensionVSIXs,CachedProfilesData,Crashpad,CacheStorage,ScriptCache,component_crx_cache,extensions_crx_cache,Service Worker/CacheStorage,logs}", Label: Leave, Kind: kindCache, Why: whyAppCache},
	{ID: "steam-games", Path: "Library/Application Support/Steam/steamapps", Label: Rebuild, Kind: kindAppData, Why: "Steam games: downloaded again"},
	{ID: "hardware-keychain", Path: "Library/Keychains/????????-????-????-????-????????????", Label: Leave, Kind: kindKeys, Why: "keychain items tied to this Mac's hardware: they cannot move (iCloud Keychain brings passwords back)"},
	{ID: "keychain-temp", Path: "Library/Keychains/*.sb-*", File: true, Label: Leave, Kind: kindKeys, Why: "a keychain's temporary file"},
	{ID: "device-support", Path: "Library/Developer/Xcode/*DeviceSupport", Label: Leave, Kind: kindDev, Why: "made again when you connect a device"},
	{ID: "simulators", Path: "Library/Developer/CoreSimulator/Devices", Label: Rebuild, Kind: kindDev, Why: "simulators: Xcode makes them again (apps and data inside them are not kept)"},
	{ID: "dev-caches-lib", Path: "Library/Developer/{CoreSimulator/Caches,Xcode/UserData/Previews,Xcode/Products}", Label: Leave, Kind: kindCache, Why: "Xcode's caches: made again"},
	{ID: "pnpm-store", Path: "Library/pnpm/store", Label: Leave, Kind: kindCache, Why: "pnpm's download cache: filled again"},

	// Inside developer tools in ~.
	{ID: "versions", Path: "{.nvm/versions,.pyenv/versions,.rbenv/versions,.rustup/toolchains,.sdkman/candidates,.asdf/installs,.volta/tools,.local/share/mise/installs,.local/pipx/venvs}", Label: Rebuild, Kind: kindDev, Why: "installed versions of a language or tool: installed again"},
	{ID: "tool-bins", Path: "{.cargo/bin,go/bin,.bun/bin,.dotnet/tools}", Label: Rebuild, Kind: kindDev, Why: "tools you installed with it: installed again"},
	{ID: "tool-downloads", Path: "{.cargo/registry,.cargo/git,.nvm/.cache,.pyenv/cache,.rustup/downloads,.rustup/tmp,.sdkman/archives,.sdkman/tmp,.asdf/downloads,.local/share/mise/downloads,.bun/install/cache,go/pkg/mod,go/pkg/sumdb,.gradle/caches,.gradle/wrapper/dists,.gradle/daemon,.gradle/native,.m2/repository,.nuget/packages,.android/cache,.conan2/p,{miniconda3,anaconda3,miniforge3,mambaforge,.conda}/pkgs}", Label: Leave, Kind: kindCache, Why: "downloads a tool keeps: fetched again when needed"},
	{ID: "gems", Path: ".gem/ruby", Label: Rebuild, Kind: kindDev, Why: "Ruby gems: installed again"},
	{ID: "extensions", Path: "{.vscode,.vscode-insiders,.vscode-oss,.cursor,.windsurf,.kiro,.antigravity}/extensions", Label: Rebuild, Kind: kindDev, Why: whyExtension},
	{ID: "android-emulators", Path: ".android/avd", Label: Ask, Kind: kindVM, Why: "Android emulators: large; make them again in Android Studio, or copy them"},
	{ID: "ai-models", Path: "{.ollama/models,.lmstudio/models}", Label: Ask, Kind: kindDev, Why: "AI models: large; download them again, or copy them"},
	{ID: "vagrant-boxes", Path: ".vagrant.d/boxes", Label: Ask, Kind: kindVM, Why: whyVM},
})

// compileRules expands {a,b} alternatives into separate rules that keep the same id,
// and splits each pattern into segments once.
func compileRules(in []rule) []rule {
	var out []rule
	for _, r := range in {
		for _, p := range expandBraces(r.Path) {
			c := r
			c.Path = p
			c.segs = strings.Split(p, "/")
			c.ord = len(out)
			out = append(out, c)
		}
	}
	return out
}

// expandBraces turns "a/{b,c}/d" into "a/b/d" and "a/c/d" (nesting allowed).
func expandBraces(p string) []string {
	i := strings.IndexByte(p, '{')
	if i < 0 {
		return []string{p}
	}
	depth, j := 0, i
	for ; j < len(p); j++ {
		if p[j] == '{' {
			depth++
		} else if p[j] == '}' {
			if depth--; depth == 0 {
				break
			}
		}
	}
	if j == len(p) {
		return []string{p}
	}
	var alts []string
	depth, start := 0, i+1
	for k := i + 1; k < j; k++ {
		switch p[k] {
		case '{':
			depth++
		case '}':
			depth--
		case ',':
			if depth == 0 {
				alts = append(alts, p[start:k])
				start = k + 1
			}
		}
	}
	alts = append(alts, p[start:j])
	var out []string
	for _, a := range alts {
		out = append(out, expandBraces(p[:i]+a+p[j+1:])...)
	}
	return out
}

// ownRules are migration-machine's own folders, wherever they are (see --own).
var ownRules = map[string]*rule{
	"install": {ID: "own-install", Label: Rebuild, Kind: kindApps, Why: "migration-machine itself: installed on the new Mac to receive the move"},
	"state":   {ID: "own-state", Label: Leave, Kind: kindSystem, Why: "migration-machine's records for this Mac (undo backups, receipts, scans): they stay here"},
	"data":    {ID: "own-data", Label: Leave, Kind: kindSystem, Why: "migration-machine's data folder: it is what gets sent, so it is not copied twice"},
}

// unitRule returns the first unit rule for rel.
func unitRule(rel string) *rule {
	for i := range unitRules {
		if unitRules[i].matches(rel) {
			return &unitRules[i]
		}
	}
	return nil
}

// partIndex finds part rules quickly: most end in a fixed name (node_modules), so
// they are looked up by that name; the rest are tried one by one.
type partIndex struct {
	byName map[string][]*rule
	wild   []*rule
}

func newPartIndex(rules []rule) *partIndex {
	ix := &partIndex{byName: map[string][]*rule{}}
	for i := range rules {
		r := &rules[i]
		last := r.segs[len(r.segs)-1]
		if strings.ContainsAny(last, "*?[\\") {
			ix.wild = append(ix.wild, r)
		} else {
			ix.byName[last] = append(ix.byName[last], r)
		}
	}
	return ix
}

// find returns the first part rule for the entry at rel (a folder unless isFile),
// checking a rule's condition with exists.
func (ix *partIndex) find(rel, name string, isFile bool, exists func(string) bool) *rule {
	try := func(r *rule) bool {
		if r.File != isFile || !r.matches(rel) {
			return false
		}
		switch {
		case r.When == "":
			return true
		case strings.HasPrefix(r.When, "sibling:"):
			return exists(path.Join(path.Dir(rel), strings.TrimPrefix(r.When, "sibling:")))
		case strings.HasPrefix(r.When, "child:"):
			return exists(path.Join(rel, strings.TrimPrefix(r.When, "child:")))
		}
		return false
	}
	var best *rule
	for _, rs := range [][]*rule{ix.byName[name], ix.wild} {
		for _, r := range rs {
			if (best == nil || r.ord < best.ord) && try(r) {
				best = r
				break
			}
		}
	}
	return best
}
