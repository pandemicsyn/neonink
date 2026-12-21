# Capture a real walkthrough

## Choose the target

For the current checkout, `./demo/launch` creates disposable copies of the three demo libraries and starts Neon Ink with its own state path. Record the commit, local changes and session directory. See `demo/README.md` for sample tasks.

For an installed or archived build, inspect `Contents/Info.plist` and verify the signature when relevant. A marketing version alone can omit a beta suffix. Match the build number to the release and tagged source. Use the requested app bundle. Check for running instances first. Preserve any user session and avoid ambiguous bundle matches.

```sh
plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist"
plutil -extract CFBundleVersion raw "$APP/Contents/Info.plist"
codesign --verify --strict "$APP"
sw_vers -productVersion

mkdir -m 700 "$RUN/session"
cp -R "demo/Field Notes" demo/Studio demo/Journal "$RUN/session/"
"$APP/Contents/MacOS/NeonInk" --state-path "$RUN/session/state.json" \
    --add-library "$RUN/session/Field Notes" \
    --add-library "$RUN/session/Studio" \
    --add-library "$RUN/session/Journal"
```

Run the launch command in a separate terminal session. For first launch, start with a fresh state path and omit all `--add-library` arguments. Verify the visible library list. The state path separates the library list and persistence. It does not guarantee separate Keychain entries or system preferences. Avoid modifying shared state. Use disposable copies for conflicts, moves and destructive checks.

## Drive and capture

Use the native Computer Use interface and its current documentation. On macOS select the exact running app path. Use the latest accessibility tree for controls, try the pointer and keyboard paths, and capture the settled window for each observation. Confirm sheets actually appear. After actions, inspect the updated state before deciding what to do next.

If the client already saves an original file, copy it into `$RUN/source/captures/`. With the Computer Use REPL that returns image bytes, the bundled local receiver saves those exact bytes. Prepare it once in the workspace with `uv run "$SKILL/scripts/audit.py" receiver "$RUN/source"`. This prints the absolute bundle path. It requires macOS and the Swift toolchain.

In Computer Use, substitute the real paths. Start with the app selection by itself. Inspect the state before capturing. Keep the bound screenshot in memory and inspect its displayed image before saving.

```js
let ink = await cua.getApp("/absolute/path/to/Neon Ink.app")
```

```js
let frame = await ink.getScreenshot()
```

Select the receiver using the printed path. Once its text area is focused, paste the name and bytes. Do not print the base64 data in chat.

```js
let sink = await cua.getApp("/absolute/run/source/Neon Ink Audit Receiver.app")
```

```js
await sink.paste("Neon Ink screenshot\nquick-empty\n" + Buffer.from(frame).toString("base64"))
await sink.getAXState()
```

Confirm the saved name, dimensions and byte count. The helper accepts a single lowercase slug and JPEG or PNG per paste, saves into the sibling `captures/` and refuses duplicates. Change the slug for each capture. Recheck app focus and the current tree before the next interaction. Keep the receiver out of the app window. Quit only instances you started. Check the running apps list after quitting, since selecting a closed bundle again can relaunch it without the state arguments.

## Choose tasks by risk

| Intent | Useful checks |
| --- | --- |
| Start reading | Empty profile, Add Library, disabled actions, shortcut behavior, what happens on relaunch |
| Find a specific note | Identically named notes in different libraries and deeply nested folders, title versus content search, no matches, scope changes |
| Read and navigate | Short and long documents, narrow and wide windows, headings, backlinks, table and code readability, focus mode, appearance |
| Review a submission | Synthetic Inbox only. Compare the highlighted row, displayed path and revision a command will affect. Check draft audience, quote anchoring, stepping and undo |
| Recover an edit | On a throwaway copy, change the file externally while editing. Inspect both revisions, compare modes, navigation, cancellation and undo |
| Inspect rich content | Use the demo HTML, Mermaid and STL samples. Check controls, isolation, loading states and recovery with the features available in this build |
| Understand access | Read the current access state without exposing tokens. Keep sharing off unless the task explicitly includes a scoped access test |

Record the shortest reproducible sequence and a before or follow-up capture when the transition matters. Separate visible keyboard focus, pointer hover, selection and open-document identity. A screenshot alone cannot establish accessibility or latency. Test those directly or state the limit. Treat sharing indicators, cursor halos and sheet compositing as possible capture artifacts. Never call an artifact a UI defect without reproducing it independently.
