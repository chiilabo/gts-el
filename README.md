# gts.el

An Emacs package for capturing tasks from any buffer, viewing incomplete Google Tasks, and adding, editing, or completing tasks with keyboard shortcuts. Navigate the list with Dired-style keys. The single-file package connects directly to the Google Tasks API without requiring a separate command-line tool.

## Requirements

This release targets GNU Emacs 31.1 on macOS. First-time browser authorization requires an Emacs build with SQLite 3.40 or later and a browser on the same Mac.

## Installation and setup

### 1. Create an OAuth client in Google Cloud

1. Enable the **Google Tasks API** in your Google Cloud project.
2. Configure the OAuth consent screen and create an OAuth client of type **Desktop app**. If your external app is in testing, add the Google account you plan to authorize as a test user.
3. Keep the issued client ID and client secret handy. [Google's desktop OAuth guide](https://developers.google.com/identity/protocols/oauth2/native-app)

### 2. Configure Emacs and `.authinfo`

Run `M-x package-install-file RET` and select [gts.el](gts.el). Add the following line to `~/.authinfo`, using your client ID for `login` and your client secret for `password`. Set the permissions of the plaintext `.authinfo` file to `0600`.

```netrc
machine oauth2.googleapis.com login YOUR_CLIENT_ID port gts-client password YOUR_CLIENT_SECRET
```

gts.el uses the `login` of the first entry matching `machine oauth2.googleapis.com` and `port gts-client` in the `auth-sources` search order. To choose a specific client, set `(setq gts-client-id "YOUR_CLIENT_ID")` in your `init.el`. This setting takes precedence.

If you customize `auth-sources`, put a writable `~/.authinfo` first in the search order so that you can save the authorization in the same file in the following step.

### 3. Authorize in your browser

1. Run `M-x gts RET`. If authorization is required, a browser opens. Choose your Google account and grant access to Google Tasks.
2. Return to Emacs, which opens the last selected list or prompts you to choose a task list.
3. To keep the authorization across restarts, run `M-x gts-save-authorization RET` and confirm the save. The refresh token is stored through `auth-source` in a `port gts-refresh` entry with the same host and login.

Cancel pending browser authorization with `M-x gts-cancel-authorization`. To start authorization directly, use `M-x gts-authorize`.

## Using gts.el

The list displays due dates and titles of incomplete tasks. `M-x gts` reopens the last list you selected, even after restarting Emacs. If no list is saved or the previous list cannot be loaded, choose from the available task lists. To switch lists, press `l` or run `M-x gts-select-list`.

| Key | Action |
| --- | --- |
| `n` / `p` | Move to the next or previous row |
| `g` | Refresh the current list |
| `l` | Choose another task list |
| `a` | Add a task by entering its title |
| `e` | Edit the current task's title |
| `d` | Mark the current task for completion |
| `u` | Unmark the current task |
| `x` | Confirm and complete the marked tasks together |
| `q` | Close the list |

Pressing `d` adds a `D` marker to the left of the row. Mark multiple tasks and press `x` to complete them. If an operation fails partway through, successfully completed tasks are unmarked and the remaining marks are preserved. If a network error occurs while adding or completing tasks, press `g` to check whether the changes were applied before trying again.

### Capture tasks from any buffer

Select some text and run `M-x gts-send-task RET` to add the selected text as a task title to the last selected task list. If the remembered list is unavailable or you have never selected a list, choose a destination. Successful additions remember that choice for subsequent commands. You can continue working in the original buffer and open `M-x gts` later to review your tasks. Authorization starts automatically if needed.

### Edit task titles

Move to a task in the list and press `e` to open its title in a separate editing buffer. Press `C-x C-s` to save the new title and return to the list, or `C-x C-k` to discard the edit. If saving fails, the editor retains your changes so you can try again.

## Renewing authorization

Google Tasks refresh tokens issued to external apps in testing expire after seven days. If Google rejects the saved refresh token when you run `M-x gts` or `M-x gts-send-task`, browser authorization starts again. After successful authorization, remove the old `port gts-refresh` entry for the same client ID from `.authinfo` and run `M-x gts-save-authorization` to save the new token. [Google's refresh token expiration rules](https://developers.google.com/identity/protocols/oauth2#expiration)

## Development

Run the following commands from the repository root.

```sh
emacs -Q -L . -l gts.el
emacs -Q --batch -L . -l gts.el -l tests/gts-test.el -f ert-run-tests-batch-and-exit
emacs -Q --batch -L . --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile gts.el
```

For manual testing with a real account, use a dedicated test list to check first-time authorization and saving, adding a task with a Japanese title, capturing selected text from another buffer, editing and canceling a title, completing tasks, and reloading the list after restarting Emacs. See the [specification (Japanese)](docs/spec.md) for the current feature set.

## Landing page

The static landing page is in `lp/gts-el/`. The English page is served at `/gts-el/` and the Japanese page at `/gts-el/ja/`. Both pages share the stylesheet and distribution files.

The downloadable ZIP includes `gts.el` and `LICENSE`. The source viewer and standalone download use `gts.el.txt`. To update the distribution files, run the following commands from the repository root.

```sh
zip -j -X lp/gts-el/gts.zip gts.el LICENSE
cp gts.el lp/gts-el/gts.el.txt
```

## License and contact

[MIT License](LICENSE) © 2026 [chiilabo](https://chiilabo.jp/). Contact [info@chiilabo.com](mailto:info@chiilabo.com).
