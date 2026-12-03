# Context

The vocabulary the maintenance passes are written in. Terms the kit owns — such
as *load-bearing* — are defined in claude-kit's `CONTEXT.md`, and this plugin
uses them as the kit defines them.

### Judging specs

**Excludable**:
A property of a single load-bearing RSpec example: the path it holds up runs
rarely and running it costs something real, so the default run may skip it. It
is tagged, never deleted, and runs when asked for. Distinct from deletable,
which is a finding that the example adds nothing.
`maintenance:rails-excludable-specs` is the one statement of it.
_Avoid_: slow, quarantined, pending, skipped

**Subsumed**:
A property of one load-bearing RSpec example relative to another, its covering
example: every break the example notices, the covering example notices too.
Shown by running both, never by how alike they read. Distinct from load-bearing,
which a subsumed example still is; from excludable, which keeps an example and
tags it; and from deletable, which finds an example adds nothing on its own — a
subsumed one adds nothing its cover does not. `/maintenance:prune-specs` is the one
statement of it.
_Avoid_: duplicate, duplicative, redundant, overlapping, covered

**Misplaced assertion**:
An assertion inside a request example that notices a break in something a lower
layer computes — a derived value, a callback's effect — so the behavior is held
up at the wrong layer. Its unit is the assertion, not the example. An assertion
about what the endpoint was sent, returned or persisted as given is the request
spec's own contract and never one. Distinct from load-bearing, which its example
still is once the assertion goes; and from subsumed, which compares two examples
— this compares an assertion with the layer that owns what it checks.
`/maintenance:prune-specs` is the one statement of it.
_Avoid_: wrong-layer test, leaky spec, over-asserting, redundant, duplicate

**Over-stubbed**:
A property of one RSpec example that stubs a real collaborator of its subject:
a break in that collaborator's real implementation goes unnoticed by every
example covering the subject. Shown by running, never by counting stubs — some
isolation hides nothing. Distinct from a tautology, which passes whatever its
subject does; an over-stubbed example exercises a real subject and may be
load-bearing over it, and is blind only to what its stubs replace. It is filed
for rewrite, not for pruning.
`/maintenance:prune-specs` is the one statement of it.
_Avoid_: over-mocked, mock-heavy, hollow, isolated, brittle
