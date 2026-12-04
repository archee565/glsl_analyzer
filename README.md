# `glsl_analyzer` (personal fork)

This is a personal fork of [nolanderc/glsl_analyzer](https://github.com/nolanderc/glsl_analyzer). It adds compiler diagnostics and is not affiliated with or supported by the upstream project.

## Added features

- Compiler diagnostics from `glslang` via `libshaderc`, loaded at runtime. `libshaderc` is required for compiler diagnostics; parser diagnostics work without it. Set `GLSL_ANALYZER_SHADERC_PATH` to use a specific library.
- Include resolution for diagnostics: quoted includes resolve relative to the includer, then configured include paths; angle includes use include paths and the workspace root. Each include is expanded once.
- Parser diagnostics published over LSP.
- Compiler initialization options: `includePaths`, `defines`, `targetEnv`, `entryPoint`, `suppressWarnings`.
- CLI options for testing: `--compile-file`, `--include-path`/`-I`, `--define`/`-D`, `--target-env`, `--entry-point`.
- Linux release binaries target gnu so `libshaderc` can be loaded at runtime.

## Existing features

- Completion
  - User-defined variables/functions.
  - Built-in types (e.g., `vecN`, `matNxM`, `texture2D`, etc.)
  - Built-in functions (e.g., `length`, `imageLoad`, `packUnorm4x8`)
  - Includes all [extensions](https://github.com/KhronosGroup/GLSL#extension-specifications-in-this-repository)
  - Fields
- Goto Definition
- Inline hover documentation for all builtin and extension functions/variables
- Support for `#include`
- Formatter

## Original project

For installation, usage, screenshots, editor setup, and upstream details, see [nolanderc/glsl_analyzer](https://github.com/nolanderc/glsl_analyzer).
