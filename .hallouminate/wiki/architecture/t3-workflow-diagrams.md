# T3 workflow diagrams: the steps and the model of each step

Each dotfiles T3 workflow has one state graph here (move-my-cheese has two). Each agent step names its model and its effort. Opus makes the judgments: plans, reviews, routing, and synthesis. Sonnet reads, builds, and verifies. Haiku runs fixed commands. Plain code owns caps, counts, and gates.

The colors show what runs a step:

```mermaid
flowchart LR
  o[Opus]:::opus
  s[Sonnet]:::sonnet
  h[Haiku]:::haiku
  c[Code, no agent]:::code
  k[Child workflow]:::child
  u{You decide}:::user
  classDef opus fill:#7c3aed,color:#fff,stroke:#5b21b6
  classDef sonnet fill:#2563eb,color:#fff,stroke:#1e40af
  classDef haiku fill:#0f766e,color:#fff,stroke:#115e59
  classDef code fill:#e5e7eb,color:#111827,stroke:#6b7280
  classDef child fill:#fde68a,color:#111827,stroke:#b45309
  classDef user fill:#dc2626,color:#fff,stroke:#991b1b
```

A step that shows a model without an effort sends no effort, so the T3 model default applies. A step that sets a role but no effort gets the effort of the role ([[architecture/dotfiles-t3-workflows]]).

## move-my-cheese, part 1: plan and approve

```mermaid
flowchart TD
  ix["Index open PRs<br/>haiku low"]:::haiku --> |text selector| se["Resolve the selector<br/>haiku low"]:::haiku
  ix --> |PR numbers| de["Read PR details<br/>haiku medium"]:::haiku
  se --> de
  de --> su["Survey each PR<br/>sonnet low"]:::sonnet
  su --> te["Find tensions<br/>sonnet medium"]:::sonnet
  su --> gr["Read recorded decisions<br/>sonnet medium"]:::sonnet
  gr --> |research is on| re["brie-ground<br/>2 questions at most"]:::child
  te --> ea{"Tension or gap?"}:::code
  gr --> ea
  re --> ea
  ea --> |none| ke["Keep-all plan"]:::code
  ea --> |some| pl["1 to 3 planners<br/>opus"]:::opus
  pl --> ad["Plan advisor<br/>opus high"]:::opus
  ad --> |revise once| rv["Revise the plan<br/>opus"]:::opus
  rv --> ad
  ad --> |approve or unsettled| ga{"Approve, answer, or revise?"}:::user
  ad --> |stop| st([Stopped]):::code
  ke --> ga
  ga --> |answer or revise| fo["Fold your input in<br/>opus"]:::opus
  fo --> ad
  ga --> |approve| ex([Part 2]):::code
  ga --> |stop| st
  classDef opus fill:#7c3aed,color:#fff,stroke:#5b21b6
  classDef sonnet fill:#2563eb,color:#fff,stroke:#1e40af
  classDef haiku fill:#0f766e,color:#fff,stroke:#115e59
  classDef code fill:#e5e7eb,color:#111827,stroke:#6b7280
  classDef child fill:#fde68a,color:#111827,stroke:#b45309
  classDef user fill:#dc2626,color:#fff,stroke:#991b1b
```

After an approval, the next pass reads the PR index and the PR details again. A head that moved ends the run with `needs-replan`. With `auto: true` and only your own PRs, the approval step is skipped.

## move-my-cheese, part 2: build, review, and land

```mermaid
flowchart TD
  a([Approved plan]):::code --> b["Build each target<br/>sonnet"]:::sonnet
  b --> |no result| sa["Salvage the last commit<br/>haiku low"]:::haiku
  sa --> |3 continuations at most| b
  b --> |one stack of kept PRs, CI criteria only| p
  b --> |any other plan| i["Integrate all targets<br/>sonnet medium"]:::sonnet
  i --> j["Judge the criteria, 8 per batch<br/>sonnet medium"]:::sonnet
  j --> |fails| x([Failed, nothing pushed]):::code
  j --> |passes| p["Push and open PRs<br/>sonnet medium"]:::sonnet
  p --> z{"Over 15 files or 800 lines?"}:::code
  z --> |yes| pr["Prepare a worktree<br/>haiku low"]:::haiku
  pr --> f["age-fanout"]:::child
  z --> |no| ag["Review<br/>opus high"]:::opus
  f --> |fails| ag
  f --> |findings| cu["Cure<br/>sonnet"]:::sonnet
  ag --> |findings| cu
  cu --> ra["Review again<br/>opus high"]:::opus
  ra --> m["Write the aged marker<br/>haiku low"]:::haiku
  ag --> |clean| m
  f --> |clean| m
  m --> po["Poll the PR, 6 rounds at most<br/>haiku low"]:::haiku
  po --> |needs work| af["/affinage<br/>opus"]:::opus
  af --> po
  po --> |ready, land is on| fv["Verify the final heads<br/>sonnet medium"]:::sonnet
  po --> |ready, land is off| d["Done advisor<br/>opus high"]:::opus
  fv --> d
  d --> |land is on, child PR| rs["Restack onto the default branch<br/>sonnet"]:::sonnet
  d --> |land is on, base is the default branch| lp
  rs --> lp["Poll the PR<br/>haiku low"]:::haiku
  lp --> |head moved since its review| rc["Review the moved head<br/>opus high"]:::opus
  lp --> |ready| mg["Merge and confirm<br/>haiku low"]:::haiku
  rc --> mg
  mg --> |next child PR| rs
  mg --> |next PR on the default branch| lp
  mg --> |all merged| rp["Mark PRs and clean up<br/>haiku low"]:::haiku
  d --> |land is off| rp
  rp --> q([Report]):::code
  classDef opus fill:#7c3aed,color:#fff,stroke:#5b21b6
  classDef sonnet fill:#2563eb,color:#fff,stroke:#1e40af
  classDef haiku fill:#0f766e,color:#fff,stroke:#115e59
  classDef code fill:#e5e7eb,color:#111827,stroke:#6b7280
  classDef child fill:#fde68a,color:#111827,stroke:#b45309
```

One stack of kept PRs with only CI criteria is its own integration, so the run skips the integration, the judges, and the final verification. The graph leaves out the failure exits after publish. Each one goes to the report.

## age-fanout

```mermaid
flowchart TD
  p["Plan the review, write the packet<br/>sonnet medium"]:::sonnet --> |fails twice| b([Blocked]):::code
  p --> r["5 reviewers at most<br/>opus, effort from the review plan"]:::opus
  r --> |one fails twice| b
  r --> d["Drop repeated findings"]:::code
  d --> c["Reconcile and write the report<br/>opus high"]:::opus
  c --> |fails twice| b
  c --> o([Report]):::code
  classDef opus fill:#7c3aed,color:#fff,stroke:#5b21b6
  classDef sonnet fill:#2563eb,color:#fff,stroke:#1e40af
  classDef code fill:#e5e7eb,color:#111827,stroke:#6b7280
```

## brie-ground

```mermaid
flowchart TD
  a["Recall research on disk<br/>sonnet medium"]:::sonnet --> |answers it| b["Check the recalled claims<br/>sonnet medium"]:::sonnet
  a --> |not a full answer| p["Plan sub-questions, 5 at most<br/>opus"]:::opus
  b --> |claims hold| s["Synthesize<br/>opus"]:::opus
  b --> |stale| p
  p --> w["Wiki lane<br/>sonnet medium"]:::sonnet
  p --> e["Web lane<br/>sonnet medium"]:::sonnet
  p --> c["Code lane<br/>sonnet medium"]:::sonnet
  p --> |deep, 3 at most| d["Deep search<br/>sonnet medium"]:::sonnet
  d --> x["Extract sources, 3 batches<br/>sonnet medium"]:::sonnet
  w --> v["Refute critical claims<br/>sonnet medium"]:::sonnet
  e --> v
  c --> v
  x --> v
  v --> s
  s --> |needs a test| t["Build a prototype<br/>opus"]:::opus
  t --> u["Check the prototype<br/>sonnet medium"]:::sonnet
  u --> k["Cap the confidence"]:::code
  s --> |settled| k
  k --> z([Cited answer]):::code
  classDef opus fill:#7c3aed,color:#fff,stroke:#5b21b6
  classDef sonnet fill:#2563eb,color:#fff,stroke:#1e40af
  classDef code fill:#e5e7eb,color:#111827,stroke:#6b7280
```

Plan and Synthesize get one redo each when they return nothing.

## deep-research

```mermaid
flowchart LR
  a["Check the question"]:::code --> |empty| x([Error]):::code
  a --> b["brie-ground"]:::child
  b --> c([Cited answer]):::code
  b --> |fails| x
  classDef code fill:#e5e7eb,color:#111827,stroke:#6b7280
  classDef child fill:#fde68a,color:#111827,stroke:#b45309
```

## triage-sweep

```mermaid
flowchart TD
  g["List open issues and PRs<br/>haiku low"]:::haiku --> |fails twice| x([Blocked]):::code
  g --> f["Cap the list, batch by 4"]:::code
  f --> r["Ground each batch<br/>sonnet medium"]:::sonnet
  r --> |missing items, once| r
  r --> |wants to close| v["Challenge the close<br/>sonnet medium"]:::sonnet
  r --> |stays open| m["Map 3 lenses<br/>sonnet high"]:::sonnet
  v --> |still open| m
  v --> |closable| l["Merge the links"]:::code
  m --> l
  l --> t["Route every item<br/>opus high"]:::opus
  t --> k["Gate the close plan"]:::code
  k --> z([Triage report]):::code
  classDef opus fill:#7c3aed,color:#fff,stroke:#5b21b6
  classDef sonnet fill:#2563eb,color:#fff,stroke:#1e40af
  classDef haiku fill:#0f766e,color:#fff,stroke:#115e59
  classDef code fill:#e5e7eb,color:#111827,stroke:#6b7280
```

The workflow only reports. It closes nothing.

## hill-climb-threads

```mermaid
flowchart TD
  s["Survey for threads<br/>sonnet medium"]:::sonnet --> a["Adopt the benchmark<br/>sonnet medium"]:::sonnet
  a --> |one per thread| c["Climb one round<br/>sonnet medium"]:::sonnet
  c --> |claims a gain| v["Verify the gain<br/>sonnet"]:::sonnet
  c --> |no gain| d{"Another round?"}:::code
  v --> |confirmed or refuted| d
  d --> |yes| c
  c --> |blocked| z([Report]):::code
  d --> |no, publish is on| p["Publish verified threads<br/>sonnet"]:::sonnet
  d --> |no| z
  p --> z
  classDef sonnet fill:#2563eb,color:#fff,stroke:#1e40af
  classDef code fill:#e5e7eb,color:#111827,stroke:#6b7280
```

A run that names its threads skips the survey.

## session-report

```mermaid
flowchart LR
  a["Run the session queries"]:::code --> |all fail| x([Error]):::code
  a --> b["Rank findings and fixes<br/>sonnet medium"]:::sonnet
  b --> c([Findings and tables]):::code
  b --> |fails| t([Error and tables]):::code
  classDef sonnet fill:#2563eb,color:#fff,stroke:#1e40af
  classDef code fill:#e5e7eb,color:#111827,stroke:#6b7280
```

## harness-climb

```mermaid
flowchart TD
  f["Find the thread ledger"]:::code --> |STOP, error, or no ledger on an undeclared thread| x([Ended]):::code
  f --> a["Check for STOP"]:::code
  a --> |STOP or error| x
  a --> |ok or paused| r["Run one /harness-climb round<br/>opus high"]:::opus
  r --> b["Check for STOP"]:::code
  r --> |agent fails| e["Read the ledger state"]:::code
  e --> x
  b --> |STOP, pause, or error| x
  b --> |tilth| c["Comparison due?"]:::code
  b --> |dotfiles| n{"Another round? 5 at most"}:::code
  c --> |due or error| x
  c --> |not due| n
  n --> |yes| r
  n --> |no| y([Done]):::code
  classDef opus fill:#7c3aed,color:#fff,stroke:#5b21b6
  classDef code fill:#e5e7eb,color:#111827,stroke:#6b7280
```

The default is one round. A round only opens PRs; you merge them.

## Keep this page true

Change the graph in the same PR as the module when a step, a model, or an effort changes. No test compares them.

Related: [[architecture/dotfiles-t3-workflows]], [[architecture/move-my-cheese-workflow]], [[architecture/workflow-fanout-caps]].

_Source: the modules in `chezmoi/dot_t3/workflows/dotfiles/` on 2026-12-25 · Updated: 2026-12-25_
