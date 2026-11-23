# The browser tests drive headless chromium (in the dev image); without it they are skipped.
exclude = if System.find_executable("chromium"), do: [], else: [:chromium]
ExUnit.start(exclude: exclude)
