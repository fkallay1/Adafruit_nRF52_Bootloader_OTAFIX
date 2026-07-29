ci: move the release build onto actions that target Node 24

Every job in the last release build carries the same warning: checkout@v4 and upload-artifact@v4
declare node20 and action-gh-release@v1 declares node16, so the runner is forcing all three onto
Node 24. That fallback works today, but when it is withdrawn - as it was for Node 12 and Node 16 -
the steps will not start at all. Since the push and pull_request triggers are commented out, the
first sign of it would be a release that produces no assets.

Bumped to the current majors that declare node24: checkout v7, upload-artifact v7,
action-gh-release v3. Worth knowing that the Node version does not track the major cleanly -
upload-artifact v5 is still node20, so v6 is the first that helps. Every input this workflow relies
on (name, path, fetch-depth, submodules, files) exists unchanged in those majors.

Tested by running a release on a fork: all 14 boards built and all 42 assets were attached, and the
"Node 20 is deprecated" annotation is gone from every job.

