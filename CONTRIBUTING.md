# Contributing

Issues and pull requests are welcome.

Before sending a change, run:

```
/usr/bin/python3 -m unittest discover -s tests -v
./build.sh && build/reaper-af.app/Contents/MacOS/reaper-af --selftest
```

- Keep the sampler to the standard library, and keep it working on the Python that ships with the Command Line Tools.
- Put process measurement and grouping in the sampler. The app draws what the sampler returns.
- Add a check for new rules, using made-up data (example.com, Example Person).
- Do not paste real process lists, paths or tab titles into issues, tests or commits.

Contributions are accepted under Apache-2.0.
