# ModelBuilder's design

ModelBuilder's objects are designed by their responsibilities (Wirfs-Brock
and Wilkerson, *Object Design*): each has a role, and each kind of work has
one place it goes. This file names the roles, says where each kind of
responsibility goes, and has a card for each main object: what it knows,
what it decides, what it does, and whom it works with. Keep it current when
an object takes on or gives up a responsibility.

The framework itself (CoreData/, the stores, momc) is described in
[ARCHITECTURE.md](../ARCHITECTURE.md).

## Roles

| Role | What it is for | In ModelBuilder |
|---|---|---|
| Information holder | Knows things and answers questions about them | `MBSelection`, `MBDiagramEntity`, `MBDiagramLink` |
| Structurer | Keeps objects together and the relations between them | `MBDocument`, `MBMappingDocument`, `MBDiagram` |
| Service provider | Does one kind of work on request | `MBModelCommands`, `CDModelCompiler` / `CDModelSerializer` (momc's) |
| Coordinator | Carries out what others ask, keeping the whole consistent | `MBModelEditor`, `MBMappingEditor` |
| Controller | Turns what the user does into requests and shows the answers | the window controllers and the parts' view controllers |
| Interfacer | Stands between the app and something outside it | the editors (`MBEditors`, `MBMappingEditors`) for bindings; `MBUpdater` for Sparkle |

## Where each responsibility goes

- **The model's own rules** (what is a valid name, what removing an entity
  takes with it, how a relationship's inverse is kept) are decided by
  `MBModelEditor`, by the property editors' validation, or by the compiler
  the document goes through. A view controller never decides them.
- **Changing the model** is `MBModelEditor`'s: every change goes through it,
  records its own inverse (granular undo, one step per user action) and is
  announced with `MBModelEditorDidChangeNotification`. Making an entity, a
  property or a fetch request is its `-add…` methods'; a controller asks for
  one and gets its name back.
- **What is selected** is the model editor's `selection` (an
  `MBSelection`, by name, so it survives a rebuilt model). Every part shows
  it and sets it; none keeps a selection of its own.
- **Geometry on the graph** (where a box goes, how a line runs, what is at a
  point) is `MBDiagram`'s. The model editor only keeps the boxes' places as
  the file's `<elements>` have them.
- **Views, menus and controls** are in XIBs. Controllers wire up only what a
  XIB cannot say: data sources' contents and items added at run time.
- **Free C functions** are only for value arithmetic and conversions that
  belong to no object (`MBMultiplicityOfRelationship`,
  `MBDiagramTextOfAttribute`, `MBUniqueName`).

## Cards

### MBDocument (structurer)

- **Knows:** the package's versions as contents XML, which one is current,
  which one is edited.
- **Decides:** the next free version name; whether a package can be read.
- **Does:** reads and writes `.xcdatamodeld` packages; adds a version,
  makes one current, switches the edited one.
- **Collaborates with:** `MBModelEditor` (the edited version),
  `MBWindowController`.

### MBModelEditor (coordinator)

- **Knows:** the edited version as a live `NSManagedObjectModel`; each
  entity's place on the graph (`entityLayouts`); the selection; the
  model's composites.
- **Decides:** whether an edit may be made (renames that clash, removals
  that would leave a dangling reference); what goes with a removal.
- **Does:** every change to the model and its layouts, each recording its
  inverse; adds entities (`-addEntity`, `-addEntityPlaced:` for one added
  on the graph), properties, fetch requests, configurations, composites;
  places entities (`-placeEntities:`, undoable) and keeps the places the
  graph laid out (`-keepLayouts:`, not an edit); announces changes and
  selection changes.
- **Collaborates with:** `CDModelCompiler` and `CDModelSerializer` (the
  contents XML), `CDModelMutator` (structural changes), the undo manager
  it is given, every part that shows the model.

### MBSelection (information holder)

- **Knows:** what is selected, by kind and by name (entity, attribute,
  relationship, fetch request, configuration, composite, fetch index).
- **Decides:** equality, so that the same thing picked twice is the same
  selection.
- **Collaborates with:** `MBModelEditor`, which resolves it against the
  model.

### MBEditors and MBMappingEditors (interfacers)

- **Knows:** one description object each (an entity, attribute,
  relationship, fetch request, the version), presented as key-value
  properties the inspector's bindings use.
- **Decides:** whether a value is valid (`validateValue:forKey:error:`).
- **Does:** sets each value through the model editor, inside one edit.
- **Collaborates with:** `MBModelEditor`, `MBInspectorViewController`,
  `MBDiagramViewController` (renaming in place validates through
  `MBEntityEditor`).

### MBModelCommands (service provider)

- **Does:** validates a version as a build would, compiles a package to a
  `.momd`, writes `NSManagedObject` subclasses.
- **Collaborates with:** `MBModelEditor`, momc's compiler,
  `CDCodeGenerator`.

### MBDiagram (structurer)

- **Knows:** a version's UML class diagram: a box per entity
  (`MBDiagramEntity`: its attributes' rows, its frame) and a line per
  association or generalization (`MBDiagramLink`: its ends' roles and
  multiplicities, its route); the diagram's bounds.
- **Decides:** where a box goes when the file has no place for it (beside
  a box it is linked to); how a line runs and which sides it leaves from;
  where an end's labels go; what is at a point or in a rectangle; where a
  new entity's box goes (`+layoutOfNewBoxAt:`).
- **Does:** lays the boxes out in layers (`-arrange`); moves boxes keeping
  their lines' bends where it can; gives its places back as the file's
  `<elements>` have them (`-layouts`); keeps the routes of an earlier
  diagram whose boxes did not move, so that a rebuild after an edit is
  cheap; draws itself on any DiagramKit surface (the canvas, SVG, PDF).
- **Collaborates with:** DiagramKit (`DKLayeredLayout`,
  `DKOrthogonalRouter`, `DKSurface`), `CDModelCompiler` (declared
  properties, composites' names).

### Window controllers (controllers)

`MBWindowController` and `MBMappingWindowController`.

- **Knows:** the window's parts and panes.
- **Does:** puts each part's view in its pane; routes the bar's and the
  menus' commands (add, remove, Delete, Editor Style) to the part that
  owns them; shows the chosen editor style (Table or Graph) and keeps it
  as a user default; validates menu items (selectors compared by name).
- **Collaborates with:** the document, the model editor, the parts.

### Parts (controllers)

`MBSourceListViewController`, `MBDetailViewController`,
`MBInspectorViewController`, `MBDiagramViewController` and the mapping
window's parts.

- **Knows:** their XIB's views and menus, and the model editor.
- **Does:** show the model and the selection; turn clicks, drags and
  typing into model-editor requests, each one edit; rebuild what they show
  when the model changes.
- **`MBDiagramViewController`** in particular: is the canvas's data source
  and delegate; makes the `MBDiagram` again after every change (following
  the one before); turns a drag into `-placeEntities:` (one undo step), a
  double-click into an in-place rename or `-addEntityPlaced:`, a pick into
  the editor's selection; says what is under the pointer on its status
  line; zooms, prints and exports.
- **Collaborates with:** `MBModelEditor`, the editors, `MBDiagram`,
  `DKCanvasView`.
