export const meta = {
  name: 'deep-research',
  description: 'Moved to T3 Code: this stub only says how to start the deep-research T3 workflow. It does no research.',
  whenToUse: 'When the user asks for deep research in Claude Code. Run the T3 command it returns in a shell instead.',
  phases: [{ title: 'Redirect', detail: 'return the T3 start command' }],
}

// Claude Code drops a bundled workflow when a user workflow has the same
// name. This stub keeps the bundled deep-research workflow (about 97 agents)
// off. The research engine is the T3 workflow in
// chezmoi/dot_t3/workflows/dotfiles/deep-research.mjs.

const START = 't3 workflow start deep-research --input \'{"project":"<checkout>","args":"<question>"}\' --key <unique-key>'

log(`deep-research runs as a T3 workflow now. Start it in a shell with: ${START}`)
return { error: `deep-research runs as a T3 workflow now. Start it in a shell with: ${START}`, question: typeof args === 'string' ? args : '' }
