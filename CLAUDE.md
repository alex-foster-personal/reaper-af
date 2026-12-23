# Notes for coding agents

- `sampler/responsible.py`: all measurement, grouping, `who` and `kill`. Stdlib only, Python 3.9.
- `Sources/ReaperAF/`: the SwiftUI app. It decodes the sampler's JSON; if you change a field there, change `RespSample` in `Responsible.swift`.
- `tests/test_responsible.py` (CLI, live process table) and `SelfTest.swift` (`--selftest`, pure rules).

Test with:

```
/usr/bin/python3 -m unittest discover -s tests -v
./build.sh && build/reaper-af.app/Contents/MacOS/reaper-af --selftest
```

Rules:

- Do not signal processes you did not start. Kill tests patch `os.kill`, except the opt-in one.
- `--chrome`, `--chrome-kill` and running the app with no flags take focus or open windows. Do not use them as tests.
- A value that cannot be read stays absent. Never substitute 0.
- Never drop the start-time check before signalling.
- Use `@ViewState`, not `@State`: see `ViewState.swift`. `@State` does not build with the Command Line Tools and the macOS 27 SDK.
