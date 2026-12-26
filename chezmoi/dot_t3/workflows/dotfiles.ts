// Managed by dotfiles: chezmoi/dot_t3/workflows/. Edit the source, then run dots sync.
// T3 loads the top-level files in this folder and ignores subfolders, so the
// workflow modules live in ./dotfiles/ and this file registers them.
import { register } from "./dotfiles/register.mjs";

register({ T3, Effect, Schema, Option });
