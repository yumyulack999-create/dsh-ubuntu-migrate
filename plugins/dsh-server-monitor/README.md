# DSH Server Monitor

Adds a live server-status panel to the DSH web interface. The panel refreshes every three seconds and shows CPU, memory, and DSH-home filesystem usage, plus host and runtime details.

The authenticated plugin endpoint reads Linux `/proc` metrics and filesystem statistics. It does not shell out or require additional packages.
