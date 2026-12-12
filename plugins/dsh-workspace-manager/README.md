# DSH Workspace Manager

The web-profile plugin adds a **Settings → Workspace migration** section.

It delegates archive creation, inspection, planning, and restoration to the existing `scripts/workspace.sh` tool. The plugin only handles the browser UI, upload staging, and downloadable response.

The import runner is detached from the DSH process before stopping the service. It pauses the watchdog while the workspace registry is being changed, then starts DSH again. Uploaded archives are staged under `DSH_HOME/workspace-import-staging` with owner-only permissions.

The plugin is installed from this repository by `install.sh` and uses only Node.js built-ins plus DSH's web server and settings slots.
