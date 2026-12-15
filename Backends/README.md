# Backends

Optional persistent-store backends for the CoreData framework, each in its own
subdirectory.  Nothing here is built by the top-level `make`, nothing here is
linked into `CoreData.framework`, and none of it adds a dependency for people
who only want the framework: a backend is an addon that an application opts
into by linking it.

| Directory    | Store type            | Requires                          | Status       |
| ------------ | --------------------- | --------------------------------- | ------------ |
| `PostgreSQL` | `CDPostgreSQLStore`   | libpq                             | experimental |
| `MySQL`      | `CDMySQLStore`        | MariaDB Connector/C or libmysqlclient | experimental |

The two SQL backends keep the same schema and behave the same way; `MySQL`'s
README lists only where its dialect differs.

A release carries each in an archive of its own, beside the framework's
(`freecoredata-postgresql-<version>-<platform>.tar.xz`, and `mysql`'s, with
`CDSQLStore` in each; `.github/release/parts.conf`), so that an app built on
FreeCoreData carries a backend and its client library only when it asks for
it, in its `.github/pins.env`:

```sh
FREECOREDATA_PARTS="postgresql mysql"
```

## How a backend plugs in

Each backend is an `NSIncrementalStore` subclass that registers itself with
`+[NSPersistentStoreCoordinator registerStoreClass:forStoreType:]` from its
`+load`, so linking the library is all an application has to do:

```objc
#import <CDPostgreSQLStore/CDPostgreSQLStore.h>

[coordinator addPersistentStoreWithType:CDPostgreSQLStoreType
                          configuration:nil
                                    URL:[NSURL URLWithString:@"postgresql://localhost/mydb"]
                                options:nil
                                  error:&error];
```

## Public API only

A backend uses only the framework's **public** headers - the same API Apple
publishes for third-party incremental stores.  It never imports a `-Private.h`
header, even though it sits in the same repository and could.

The reason is that a store written this way also compiles and runs against
Apple's CoreData on macOS, which means its test suite can be arbitrated by the
implementation this project is a port of, exactly as the framework's own suite
is.  That is the single most useful debugging tool this project has, and it is
worth the small amount of code that has to be reimplemented publicly (value
transformers, entity-inheritance checks) to keep it.

This costs less than it sounds.  The result objects a store has to hand back -
`NSBatchUpdateResult` and its siblings - are built inside the framework with
an initializer that is private, but nothing stops a backend from producing one
publicly: those classes declare no designated initializer, do not mark `init`
unavailable, and expose `result`/`resultType` as readonly properties, so a
subclass carrying its own values answers both messages perfectly well.  The
persistent store coordinator returns whatever the store gives it, unchanged.

What public API genuinely does not offer is a way to read a persistent history
request: whether it is a fetch or a purge, and what it is anchored to, are
private to the framework - and to Apple's, which publishes exactly the same
three accessors (`token`, `fetchRequest`, `resultType`) and no more.  The
distinction is not a class either: `+fetchHistoryAfterDate:` and
`+deleteHistoryBeforeDate:` both return a plain `NSPersistentHistoryChangeRequest`,
on Apple as here, so `isKindOfClass:` cannot separate them.

This framework therefore publishes what a store needs, as additions of its
own: `-isPurgeRequest`, `-anchorDate` and `-anchorTransactionNumber` for
reading a request, and factory methods on `NSPersistentHistoryTransaction`,
`NSPersistentHistoryChange` and `NSPersistentHistoryToken` for building what
a store answers with.  A backend that uses them declares them in its own
source rather than importing a header, so the same file still compiles
against Apple's CoreData, and guards every call with a runtime check that is
false there.  `PostgreSQL` does exactly this, and reports history as an
unsupported request type when built against Apple's framework.  See the individual backend's
README for what it does and does not implement.

Reading rows ahead works the other way round: the framework asks the store,
by `respondsToSelector:`, so the store implements two methods and imports
nothing.  `-_rowsForObjectIDs:` reads many rows in a few queries, and
`-_writeGeneration` counts the store's writes.  With them, FreeCoreData reads
the rows of the faults a fetch found in one query per 500 rather than one per
fault. A fetch with a `fetchBatchSize` reads them one batch at a time, as
Apple's SQLite store does. A row read before the store's last write is not
used. Apple's framework never calls the two methods.

## External binary data

A Binary Data attribute can allow external storage
(`allowsExternalBinaryDataStorage`), as in Apple's Core Data, where a SQLite
store then keeps a value larger than 128 KiB in a file of its own.  Neither
server has anything to put such a value in but its own tables: PostgreSQL
keeps a large `bytea` out of line in its TOAST table, and InnoDB a large
`LONGBLOB` on overflow pages, both already, and neither has a column that is a
file.  So these stores keep every value in its row, unless they are told
where else to keep it.

They are told with `CDExternalDataStoreOption`, a FreeCoreData addition: an
object that keeps bytes under a name, gives them back, and takes them away
(the `CDExternalDataStore` protocol).  Given one, a store keeps a value over
128 KiB there and only its name in the row, and lets go of it when the value
is written over or the row deleted, by a save or a batch request.  On a
server that might be S3; `CDFileExternalDataStore` keeps them as files in a
directory.  The column holds the SQLite store's format either way (a byte in
front of each value: 1 and the bytes, or 2 and the name), so a store can be
given one later and read what it wrote before.  The protocol is declared in
the store's source, as the history additions are, so it still builds against
Apple's CoreData, where nothing gives it one.

## Arrays of values

An attribute holding an array of values - strings, numbers, booleans, dates,
UUIDs - is a Transformable in Core Data, and a Transformable is an archive no
store can look inside, so a predicate over one is evaluated in memory over
every row the rest of the predicate leaves.  FreeCoreData lets a model say
that such an attribute is an array of one element type, with a `userInfo`
key on the attribute:

| Key | Value |
|---|---|
| `CDArrayElementType` | `String`, `Integer 16`, `Integer 32`, `Integer 64`, `Double`, `Float`, `Decimal`, `Boolean`, `Date` or `UUID` |

Model Builder edits it as any other `userInfo` entry, and `momc` keeps it.
Apple's Core Data carries `userInfo` and ignores it, so the same model opens
there as the archive it always was.

These stores, and the framework's SQLite store, then keep the value as JSON:
`jsonb` in PostgreSQL, `JSON` in MySQL and MariaDB (which keeps it as
`longtext`), JSON text in SQLite.  Each element is written as a column of
its type holds it: a date as its reference-date interval, a UUID as its
uppercase string, a decimal as a string (so that no server reads it as a
double), and a NaN or an infinity as the string `"NaN"`, `"Infinity"` or
`"-Infinity"`, JSON having no number for them.  An absent array stays
`NULL`, apart from an empty one; an element may be `NSNull`, which is JSON's
`null`.

And they ask inside it, in the statement, for these forms:

- `ANY tags == 'x'` and every other comparison the stores translate
  for a column of the element type (`[c]` included), `ALL tags ...`,
  `NONE tags ...`;
- `'x' IN tags` and `tags CONTAINS 'x'`, which for an array are both
  membership;
- `tags.@count` and `SUBQUERY(tags, $t, <$t compared with constants>).@count`,
  or the same as a function: `count:(tags)`, `count:(SUBQUERY(...))`.

The meaning is NSPredicate's in memory, as Apple's Foundation evaluates it,
which is not always SQL's: `!=` holds for a `null` element (and so it is
`v IS NULL OR v <> $1`), `ALL` and `NONE` hold for an absent array, and the
count of an absent array is nil, which only `!=` holds for.  What the
frameworks answer differently stays in memory: comparing an element with
nil (gnustep-base has a `null` element equal to nil, Apple's Foundation has
nothing equal to it) and `CONTAINS[c]` over an array (which ignores `[c]`).
So does a decimal element in SQLite, which keeps it as text, and a NaN or
infinite element compares as nothing in SQL (in PostgreSQL an infinity
compares as itself).  The elements are made rows by
`jsonb_array_elements_text`, `JSON_TABLE` and `json_each`; ANY and ALL are
counts of those rows rather than `EXISTS`, which MySQL 8.4 answers wrongly
over a correlated `JSON_TABLE` (false for every row).

The mark is not in any version hash, so a store records which columns hold
arrays, and of which type, in its metadata (`CDSQLArrayColumns`), and
compares that with the model on every open.  A column whose attribute has
been marked, or unmarked, or given another element type, is converted in
place - every row read and written again, archives becoming JSON or JSON
archives - when the store is opened with `CDSQLStoreMigrateSchemaOption`
(the SQLite store: `NSMigratePersistentStoresAutomaticallyOption`), and the
store is refused with `NSPersistentStoreIncompatibleVersionHashError`
otherwise.

A store made with arrays of values is not one Apple's Core Data can read
back: its SQLite store would find JSON where it expects an archive.

## Composite attributes

A composite attribute (`NSCompositeAttributeDescription`, Apple's from
macOS 14) is kept as the framework's SQLite store keeps it, and as Apple's
does: each element has a column of its own, named after the element alone
(`ZLATITUDE`; `ZLATITUDE1` where two properties of a table share the name),
and a composite inside a composite is stored as its elements' columns. A row
whose elements are all NULL reads back as nil.

A key path to an element is a column: `location.latitude` in a predicate
or a sort descriptor is asked for in SQL, after to-ones too
(`place.location.latitude`). A composite compared whole (`location == nil`)
is evaluated in memory. So is a composite in `propertiesToFetch` or
`propertiesToGroupBy`, for which the whole request is shaped in memory.
Adding a composite to a model adds its columns when the store is migrated.

The class is looked up by name, so the stores still load on a system whose
Core Data has none.

### Distances

The distance from a point to a composite with `latitude` and `longitude`
elements, `FUNCTION(location, 'cd_distanceToLatitude:longitude:', 46.52, 6.63)`
(`CDDistanceExpression` in `CoreData/CDDistance.h`), is written as the
haversine formula in SQL, in metres on a sphere of 6 371 008.8 m. In a
predicate (`<`, `<=` and `BETWEEN` add the circle's bounding box on the two
columns, which an index over them serves), and as an expression description
in a dictionary request's `propertiesToFetch`, which the request can sort by
and limit, so "the ten nearest" is one statement. A point without a latitude
or longitude has a nil distance, which compares as nil does in memory. The
distance is asked in SQL for a composite of the fetched entity itself; one
reached through a relationship is evaluated in memory.

### Spatial indexes

A fetch index element may name an element of a composite by its key path
(`location.latitude`; FreeCoreData's own, see the top-level README), and
its index is of that element's column. An R-tree fetch index of two
elements, a point's, is a GiST index of the point on PostgreSQL
(`USING gist (point("ZLATITUDE", "ZLONGITUDE"))`), and a fetch whose
predicate bounds both - ranges ANDed, or a distance below a radius - adds
`point(...) <@ box(...)`, which that index serves; one that leaves either
unbounded does not, since a row without that value is in no box yet may
match. Any other R-tree index, and every one on MySQL and MariaDB, is a
B-tree of its columns, which the ranges and a distance's bounding box use
as they are. (MySQL's and MariaDB's SPATIAL indexes need a NOT NULL
geometry column of their own, which a nullable point's columns are not.)

## Asking whether the database answers a fetch

A fetch whose predicate does not translate still answers, from memory,
however many rows that reads.  A caller with a bound of its own - ODataKit
refuses a query past so many rows in memory - asks first with
`-_answersFetchRequestInDatabase:`, by `respondsToSelector:`: these stores and
the framework's SQLite store answer YES when the request's predicate
translates with nothing left to evaluate in memory and its sort descriptors
translate too.  The answer is the translation the fetch would make, not a
guess.

## Rows kept between requests

As Apple's coordinator does, FreeCoreData's keeps the rows a store answered
while some context holds their objects, so that a fault in another context
need not go to the server.  A server's contexts, one for each request, are
let go of before the next request comes, and the rows with them.  A store
added with `CDRowCacheRetainedRowsOption`, a FreeCoreData addition, keeps
that many of them besides, the least recently used forgotten first, for the
coordinator's next contexts to fill their faults from.  Another process's
writes are not seen in a row kept so: give the store
`CDRowCacheRetentionIntervalOption`, the seconds after which a row is read
again, or merge what the other processes saved
(`mergeChangesFromRemoteContextSave:intoContexts:`).  A context whose
`stalenessInterval` is 0 always reads the server.

## What the backends share

`Common/` holds the half of a SQL backend that does not depend on which
server is at the other end: `CDSQLStore` (schema, object IDs, faulting,
predicate and sort translation, saving, batch requests, optimistic locking,
history, migration) and `CDSQLQuery` (the statement being built).  A backend
subclasses `CDSQLStore` and supplies a driver and a dialect - a few hundred
lines each.

`Common/` is a library of its own, `libCDSQLStore`, which every backend
links (on GNUstep a shared library, which `make -C Backends/PostgreSQL`
builds and installs along with the backend; on macOS the `CDSQLStore`
static library target in each backend's project, linked next to the
backend's). It used to be compiled into each backend, which left a process
that loaded both with two classes named `CDSQLStore`: the runtime kept one,
and the other backend's store class answered with `NSIncrementalStore`'s
abstract methods. `Common/Tests/CDSQLBackendsTogetherTests.m` loads both
backends into one process and, given both servers, opens a store of each
(`make -C Backends/Common/Tests run-tests`).

`Common/Tests/` holds the tests, for the same reason: the two backends have
the same job, and a test that passes against one server and was never run
against the other is worth little.  `CDSQLStoreTestCase` is the fixture and
the hooks a backend fills in (which store class and type, which environment
variable carries the URL, its option keys, and how to cut the store's
connection); `CDSQLStoreTestBodies.inc` is the 67 tests themselves, which
each backend's suite `#include`s inside its own `@implementation`.

The include is not a style choice.  GNUstep's XCTest runner discovers only
the test methods a class declares itself, so a concrete subclass of a base
class full of tests runs nothing at all - silently, reporting success.
Including the bodies gives each backend's class its own copy of every test,
which both that runner and Apple's find.  What a backend adds to its own
suite is what cannot be written against both servers.

## Grouped and aggregated fetches

A `NSDictionaryResultType` request that groups rows, or computes an aggregate
over them, is one statement to a SQL database and a full table scan to anyone
who shapes the rows after fetching the objects.  Apple's CoreData hands the
whole request - grouping, `havingPredicate`, sort descriptors and all - to the
store.  This framework used to shape those rows itself for every store, which
was correct but read the whole table, and could not sort by an aggregate's
name at all: the name belongs to the row, not to any object.

A store may now say it will do the work, by answering
`-_canShapeDictionaryRequest:`.  The framework asks with
`respondsToSelector:`, so no store has to know about it, and a store that
answers `NO` - or is not asked, because several stores are affected - gets the
in-memory shaping as before, now ordered after the rows are built rather than
before.  `CDSQLStore` answers by building the very query the fetch would run
and saying yes if it came out, so it never claims more than it can express;
what it cannot express (a predicate that does not translate exactly, or a
second to-many join) it leaves to the framework.

An aggregate whose key path crosses a relationship is joined in with a LEFT
JOIN, so `count:(employees)` and `sum:(employees.age)` are one statement and
a company with no employees still answers, with nought.  Crossing a to-many
multiplies the rows, so one such crossing is allowed per request and a second
- or a local aggregate counted alongside one - is declined rather than
answered with the product.

Two aggregates over the *same* relationship share that one join, which is
where these backends and Apple's own SQLite store part company: Apple joins
the relationship once per aggregate, so asking for `count:(employees)` and
`sum:(employees.salary)` together joins ZEMPLOYEE twice and multiplies the
rows - two employees earning ten each come back as four earning forty
(observed on macOS 2026-09-24).  These backends, and this framework when it
shapes the rows itself, count each row once.  It is the one place where the
backends deliberately do not reproduce Apple's answer, because Apple's
answer is arithmetic nobody asked for.

Nothing here is needed on Apple's CoreData, which never sends the message.

## Continuous integration

The backends are built and tested by the repository's one workflow,
`.github/workflows/build.yml`, on every push, pull request and tag - there is
no path filter, so a change to `CoreData/` is checked against them as well as
one here: a store is a client of the framework's public API, so a change there
can break a backend without touching a file here.  The workflow calls
gnustep-release-actions' shared workflows; what is FreeCoreData's own is in
the hooks under `.github/release/`.

On Linux (`linux-build.sh`, on gnustep-patches' GNUstep image) it builds the
framework and both backends and runs each suite against a server:
PostgreSQL 16, MySQL 8, and MariaDB 11 through the MySQL backend, which is
written for both and cannot be assumed correct on one from a run on the
other; then both stores' shared suite in one process.  gnustep-release-actions
starts the servers (`databases: postgres mysql mariadb` in `build.yml`) in
containers on fixed ports - PostgreSQL 5432, MySQL 3306, MariaDB 3307, user
`postgres` or `root`, password `test` - and hands the hook their URLs as
`POSTGRES_URL`, `MYSQL_URL` and `MARIADB_URL`.

On macOS (`macos-build.sh`) it installs Homebrew's `libpq` and
`mariadb-connector-c` and builds both backends' test bundles against Apple's
CoreData.  That is the check the public-API-only rule needs - one private
method and it stops compiling - while running the suites there would need
servers on the runner, which is left to whoever wants it locally.

The suites skip themselves when no URL is configured, which is right on a
machine with no server and wrong in CI, where a database that failed to start
would leave a green run that tested nothing.  CI therefore sets
`CD_TEST_REQUIRE_DATABASE`, which turns the skip into a failure.
