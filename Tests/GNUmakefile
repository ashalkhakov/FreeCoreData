BUNDLE_NAME = CoreDataTests

OBJC_RUNTIME_LIB = ng
RUNTIME_VERSION = gnustep-2.0
GS_WITH_ARC = 1

include $(GNUSTEP_MAKEFILES)/common.make

CoreDataTests_OBJC_FILES = \
	MemoryIncrementalStore.m \
	VersioningTestModels.m \
	NSManagedObjectModelTests.m \
	NSFetchRequestTests.m \
	NSPersistentStoreCoordinatorTests.m \
	NSManagedObjectContextTests.m \
	CDRowValuesTests.m \
	NSFetchedResultsControllerTests.m \
	NSManagedObjectValidationTests.m \
	NSManagedObjectLifecycleTests.m \
	NSMergePolicyTests.m \
	NSPersistentStoreCoordinatorTypeMismatchTests.m \
	NSPersistentStoreRequestTests.m \
	NSIncrementalStoreNodeTests.m \
	NSIncrementalStoreTests.m \
	NSXMLPersistentStoreTests.m \
	NSSQLitePersistentStoreTests.m \
	NSTransformableAttributeTests.m \
	NSCompositeAttributeTests.m \
	NSDerivedAttributeTests.m \
	NSCountAndExistingObjectTests.m \
	NSManagedObjectPredicateTests.m \
	NSPendingChangesFetchTests.m \
	MomcCompiledModelTests.m \
	MomcSerializerTests.m \
	CodeGeneratorTests.m \
	CodegenBuildTests.m \
	CGBBook.m \
	../Tools/momc/CDModelCompiler.m \
	../Tools/mapc/CDMappingCompiler.m \
	../Tools/mapc/CDMappingSerializer.m \
	../Tools/momc/CDModelSerializer.m \
	../Tools/momc/CDCodeGenerator.m \
	NSUUIDAndOrderedRelationshipTests.m \
	NSManagedObjectContextUndoTests.m \
	NSManagedObjectContextConcurrencyTests.m \
	NSManagedObjectContextParentingTests.m \
	NSPersistentContainerTests.m \
	NSAsynchronousFetchTests.m \
	NSBatchRequestTests.m \
	NSTransientRelationshipTests.m \
	NSPersistentHistoryTests.m \
	VersionHashTests.m \
	MappingModelTests.m \
	FetchIndexTests.m \
	StoreVersioningTests.m

CoreDataTests_INCLUDE_DIRS = -I.. -I../CoreData -I../Tools/momc -I../Tools/mapc

# Link and run against the freshly built, uninstalled framework in the
# source tree, not whatever CoreData is installed in the GNUstep domains.
FRAMEWORK_BUILD_DIR = $(firstword $(wildcard $(CURDIR)/../CoreData.framework/Versions/Current) $(CURDIR)/../CoreData.framework)

ADDITIONAL_LIB_DIRS += -L$(FRAMEWORK_BUILD_DIR) -L$(GNUSTEP_SYSTEM_LIBRARIES)
CoreDataTests_OBJC_LIBS += -lCoreData -lXCTest -lsqlite3 -ldispatch

XCTEST ?= xctest

# Dogfood the model compiler: MomcFixture.xcdatamodeld is compiled with
# the freshly built momc through the same makefile fragment other
# projects use, and lands in the bundle's resources.  (On macOS, Xcode
# compiles the identical source with Apple's momc.)
#
# momc runs under a PINNED library path: the build-tree framework
# first, then the GNUstep library domains - deliberately ahead of
# whatever the surrounding environment prepended (a CI shell that puts
# a prefix's bare lib/ directory first would otherwise hand momc any
# stale copies living there).
CoreDataTests_XCDATAMODELD_FILES = MomcFixture.xcdatamodeld CodegenFixture.xcdatamodeld \
	MappingFixture.xcdatamodeld
# The mapping model between MappingFixture's two versions, compiled by
# Xcode's mapc and checked in: there is no mapc here, and a mapping model
# can only be authored in Xcode's editor anyway.
CoreDataTests_RESOURCE_FILES += MappingFixture.cdm
# The mapping model's source as well, so a test can compile it with this
# project's own compiler and check the two agree.  (Xcode's build compiles
# it instead, so on macOS only the compiled one is in the bundle.)
CoreDataTests_RESOURCE_FILES += MappingFixture.xcmappingmodel
# CodegenFixture's classes are generated as the bundle builds.
CoreDataTests_COREDATA_CODEGEN = yes
MOMC = LD_LIBRARY_PATH="$(FRAMEWORK_BUILD_DIR):$(GNUSTEP_LOCAL_LIBRARIES):$(GNUSTEP_SYSTEM_LIBRARIES):$$LD_LIBRARY_PATH" PATH="$(FRAMEWORK_BUILD_DIR):$(GNUSTEP_LOCAL_LIBRARIES):$(GNUSTEP_SYSTEM_LIBRARIES):$$PATH" \
       ../Tools/momc/obj/momc

include ../coredata-model.make

MomcFixture.momd CodegenFixture.momd MappingFixture.momd _cd-codegen: ../Tools/momc/obj/momc

.PHONY: momc-tool
momc-tool:
	$(MAKE) -C ../Tools/momc

../Tools/momc/obj/momc: momc-tool

-include GNUmakefile.preamble

include $(GNUSTEP_MAKEFILES)/bundle.make

-include GNUmakefile.postamble

# Custom rules live below the bundle.make include so that plain 'make'
# still defaults to building the bundle.
.PHONY: check run-tests framework
framework:
	$(MAKE) -C ..
	$(MAKE) -C ../Tools/momc

run-tests: framework all $(BUNDLE_NAME).bundle
	@echo "Running XCTest bundle: $(BUNDLE_NAME)"
	. $(GNUSTEP_MAKEFILES)/GNUstep.sh; \
	LD_LIBRARY_PATH="$(FRAMEWORK_BUILD_DIR):$$LD_LIBRARY_PATH" PATH="$(FRAMEWORK_BUILD_DIR):$$PATH" \
	$(XCTEST) "$(BUNDLE_NAME).bundle"
