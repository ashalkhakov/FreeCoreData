# ModelBuilder

Document-based AppKit editor for Xcode `.xcdatamodeld` packages — the
GNUstep counterpart of Xcode's Core Data model editor.

![ModelBuilder on GNUstep/Linux with the Eau theme](../Screenshots/ModelBuilder-Linux.png)

The document **is** an `NSManagedObjectModel`. Opening a package runs
the version XML through `CDModelCompiler` (momc's parser); saving runs
the live model back through `CDModelSerializer` (its inverse). The
editor, the compiler and the runtime therefore share one schema
implementation — there is no separate editor-side model, and
`compile(serialize(model))` is covered by the round-trip tests in
`Tests/MomcSerializerTests.m` on both GNUstep and macOS.

Lives at the **FreeCoreData repo root** (`ModelBuilder/`), next to
`Tools/momc` and `coredata-model.make`.

Built for GNUstep (libobjc2 / clang, ARC, GSXib5) and for macOS.

## Layout

The window layout lives in `MBDocumentWindow.xib`, modeled closely on
Xcode's Core Data editor and loaded by AppKit on macOS and by GSXib5
on GNUstep.  `MBWindowController` adds only behavior: outlet wiring,
target/action, runtime column identifiers, popup population.  Three
panes in a split view, like Xcode's editor:

| Pane | Contents |
|---|---|
| Left | Source list — ENTITIES, FETCH REQUESTS, CONFIGURATIONS (headed by the implicit, read-only **Default**), COMPOSITE ATTRIBUTES — with "+/− Entity" and "+/− Attribute" segmented controls in the bottom bar |
| Center | The selected item's editor: Attributes and Relationships tables in collapsible sections (JUInspectorView) for an entity, with Xcode's popup columns for Type, Destination and Inverse; "Fetch all" popup and predicate editor (with a T/S source toggle) for a fetch request; the entity membership checklist for a configuration, where selecting an entity shows it in the inspector; a composite's elements, named and typed in place, with +/− |
| Right | DMTabBar (Identity / Data Model tabs) over the inspector — the Identity page for the model version (its Identifier), the Data Model page for the selection (entity, attribute, relationship or fetch request), with per-type attribute pages, validation, uniqueness constraints, `userInfo` tables and versioning fields |

The vendored `ThirdParty/` controls (DMTabBar, JUInspectorView — both
MIT) supply the Xcode-style inspector chrome.  The side panes keep their
width as the window resizes and the center takes the difference; the
inspector scrolls when the window is shorter than its sections.

The **Model** menu (in `MainMenu.xib`, routed through the responder
chain) adds entities, fetch requests, configurations, composite attributes, attributes and
relationships, and holds **Create NSManagedObject Subclass…**
(Xcode-identical sources from `CDCodeGenerator`), **Add Model Version**
(duplicates the edited version under the next free "Model N" name),
**Make Current Version** (moves the `.xccurrentversion` pointer), a
**Model Version** submenu for switching (filled in by `main.m`; the
edited version is checked, the current one marked), **Validate**
(serializes and recompiles through momc, reporting its errors and
warnings), **Compile to momd** and **Remove Entity**.  The window title
shows the edited version.

## The graph

The centre has two styles, as Xcode's had: **Table** (the pages above)
and **Graph**, picked in the bottom bar or under Model > Editor Style;
the last one picked is kept for the next window.  The graph draws the
model version as a UML class diagram with
[DiagramKit](https://github.com/ashalkhakov/DiagramKit):

- an entity is a class box — its name ({abstract} under it when it is),
  then a row per attribute it declares: `name : Type`, `[0..1]` when it
  is optional, `/` before a derived one's name, a composite's or a
  transformable's class name as its type;
- a relationship and its inverse are one line, each end with its role
  name and multiplicity (`1`, `0..1`, `*`, `1..*`, `2..5`, `{ordered}`);
  a relationship without an inverse has an open arrow at its
  destination, and a cascade delete rule a filled diamond at the end
  that owns;
- a sub-entity points at its parent with a hollow triangle.

Clicking a box, a row or a line selects the entity, attribute or
relationship in the source list and the inspector, and selecting there
shows it on the graph.  Boxes are dragged (one undo step, kept in the
file's `<elements>`, where Xcode keeps them); a box the file has no
place for is laid out beside the boxes it is linked to, and **Arrange**
lays them all out again, parents above their children.  Double-clicking
a box's name renames the entity in place, double-clicking nothing adds
an entity there, and each part's menu adds attributes and
relationships, renames and deletes; Delete removes what is selected.
The toolbar zooms, prints, and exports the graph as PDF, PNG or SVG.

`MBDiagram` is the diagram (boxes, lines, where each goes, what is at a
point, drawing on any DiagramKit surface); `MBDiagramViewController`
shows it in `MBDiagram.xib`'s canvas and turns what is done there into
`MBModelEditor` edits.  `docs/DESIGN.md` has their cards.

## What it edits

- Entity name, class, parent, abstract, uniqueness constraints,
  codegen (Manual/None, Class Definition, Category/Extension), version
  hash modifier, renaming identifier, `userInfo`
- Attribute name, type (including `UUID` and `URI`), optional /
  transient, per-type defaults (dates through date pickers), scalar
  type, validation (numeric min / max, string length and regular
  expression, date bounds), derivation expression
  (`uppercase:(title)`, `now()`, key paths — the Derived checkbox
  prompts for it), transformer name and custom class for
  Transformable, version hash modifier, renaming identifier, `userInfo`
- Relationship name, destination, inverse, to-one / to-many, ordered,
  delete rule, min / max count, optional / transient, version hash
  modifier, renaming identifier, `userInfo`
- Fetch request template name, entity, fetch limit, batch size, result
  type, the include / return flags, predicate
- Configuration name and entity membership (the implicit Default
  configuration lists every entity and is not editable)
- Composite attributes (Apple's, from macOS 14): the model's composites
  — added, renamed, and removed while nothing is made from them — and
  their elements' names and types; an attribute of type Composite picks
  its composite on its type's page.  Every attribute made from a
  composite follows its edits, and a composite nothing uses yet is kept
  in the file.  An element picked on its composite's page is inspected
  as an attribute is - its optional flag, default and validation - each
  change one undo step.  With FreeCoreData's Core Data (on GNUstep), a
  fetch index may have a composite's element by its key path
  (`location.latitude`), which Apple's Core Data does not index
- Model versions (add, switch, set current), and each version's
  Identifier — Xcode's File inspector field, written as
  `userDefinedModelVersionIdentifier` and compiled into the model's
  `versionIdentifiers` — on the Identity page when no entity is selected

Structural changes with graph-wide consequences — deleting an entity,
changing an entity's parent — are applied to the XML and recompiled, so
momc renormalizes relationships, configurations and subentity wiring in
one step and invalid edits are rejected with the compiler's error.

Every edit can be undone and redone.  Undo is granular: each change
records its own inverse against the description object it changed (not
its name, so it survives renames), removals put back the same object at
the same index, and the graph-wide changes above swap the previous model
back.  One user action is one step, and undoing to the saved state
clears the document's edited mark.  Typing in a field has its own undo
until the field commits.

Uniqueness constraints and every other schema feature momc understands
survive open/save untouched even where the editor has no UI for them
yet: the document round-trips through the same serializer the tests
pin down.

## Compiling and decompiling

Validate runs momc in-process. From the command line, the sibling tool
compiles and — new — decompiles:

```
Tools/momc/obj/momc Model.xcdatamodeld Model.momd
Tools/momc/obj/momc --decompile Model.momd Model.xcdatamodeld
```

`--decompile` turns a compiled artifact back into editable source
(every version, `.xccurrentversion` reconstructed), which is how an
existing `.momd` is imported into the editor.

## GNUstep

```
. /usr/share/GNUstep/Makefiles/GNUstep.sh
cd ModelBuilder
make
openapp ./ModelBuilder.app
```

`MainMenu.xib` and `MBDocumentWindow.xib` are the app's main nibs,
with a XIB per part; all load through GSXib5.  The graph needs
DiagramKit (`DIAGRAMKIT_VERSION` in `.github/pins.env`), installed in
the GNUstep prefix; gnustep-release-actions' `deps.sh linux` puts the
pinned release there.  The GNUstep fixes the app depends on (table
column autoresizing in libs-gui, among others) are carried in
[gnustep-patches](https://github.com/ashalkhakov/gnustep-patches) until
they are upstream; CI and the releases build on the stack it publishes.

Linux users get ModelBuilder in FreeCoreData's AppImage from the tagged
releases (GNUstep stack and Eau theme inside), built by
`.github/workflows/build.yml` through gnustep-release-actions, with the
hooks in `.github/release/`.

## macOS

Open `ModelBuilder/ModelBuilder.xcodeproj` and run the **ModelBuilder**
scheme.  It links Sparkle and DiagramKit from `.deps/` at the repository
root, fetched at the versions `.github/pins.env` names by
gnustep-release-actions' `scripts/deps.sh apple`.  Tagged releases also publish a signed, notarized universal app,
which updates itself with Sparkle (ModelBuilder > Check for Updates…;
`MBUpdater-Apple.m`; on GNUstep `MBUpdater.m` does nothing and the item is
removed, the AppImage being updated by Gear Lever or AppImageUpdate). The app registers `.xcdatamodeld` / `.xcdatamodel` as document
packages and builds against Apple CoreData — the compiler and
serializer sources are portable and are cross-verified against Apple's
classes by the test suite.

## Why this exists

Xcode's model editor is the stock tool on a Mac. On GNUstep there is no
equivalent, and FreeCoreData example models are otherwise edited by
hand (issue #11). ModelBuilder is that editor: same XML Xcode writes,
same three-pane shape as the Xcode designer, with momc as the single
authority on what the XML means.
