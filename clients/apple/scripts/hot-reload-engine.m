// Simulator-only hot-reload engine for the Oppi Debug app (see hot-reload.ts).
//
// hot-reload.ts injects this dylib at launch with SIMCTL_CHILD_DYLD_INSERT_LIBRARIES; the app
// binary never contains it. It watches an inbox directory on the host for numbered reload
// requests (`<seq>.json`, naming a recompiled one-file dylib or a refusal), checks each dylib
// against the running app, loads it with dlopen, repoints the app at the new code, refreshes
// the visible screen, and appends one JSON line per load to the host event log.
//
// Repointing, written against dyld, Mach-O and the ObjC runtime only:
//  - The app's Debug image is linked with `-interposable`, so every call to an exported symbol
//    goes through a pointer slot. For each code symbol the new dylib defines that the app also
//    has (exported, or local with the same mangled name), every pointer-sized word in the app's
//    (and earlier reloads') data segments that holds an old address of it is rewritten to the
//    new address. That covers the call slots, Swift class vtables, witness tables, and any
//    other static function table.
//  - ObjC method lists of the app's class get the new dylib's IMPs (method_setImplementation,
//    which also flushes method caches).
//  - Exported identity symbols stay the app's: the new dylib is linked with `-interposable` too,
//    and its own call slots for type metadata accessors, global addressors and lazy witness
//    table accessors are pointed back at the app's.
//
// A reload is refused, before anything is repointed, when the new code could not run as one
// with the app's live state: a changed type shape (descriptors: fields, enum cases, vtable and
// protocol requirements, opaque result types; sizes), a class whose metadata the runtime builds
// on the heap (generic, or with a resilient superclass) or an app ancestor of one (their vtables
// are copies no slot rewrite reaches), or async functions (callers reach their bodies through
// async function pointers in __TEXT). The watcher has already refused, from the object file, a
// changed interface, private or local types the new code would duplicate, and stored statics.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <mach/mach.h>
#import <objc/runtime.h>
#import <sys/stat.h>

#pragma mark - Pointer map

// Open-addressing map from an old code address to its current replacement.
typedef struct {
  uintptr_t *keys;
  uintptr_t *values;
  size_t capacity;
  size_t count;
  uintptr_t min;
  uintptr_t max;
} PtrMap;

static size_t ptrmap_slot(const PtrMap *map, uintptr_t key) {
  uintptr_t h = key * 0x9E3779B97F4A7C15ull;
  return (size_t)(h >> 7) & (map->capacity - 1);
}

static void ptrmap_put(PtrMap *map, uintptr_t key, uintptr_t value);

static void ptrmap_grow(PtrMap *map) {
  size_t capacity = map->capacity ? map->capacity * 2 : 1024;
  PtrMap bigger = {calloc(capacity, sizeof(uintptr_t)), calloc(capacity, sizeof(uintptr_t)), capacity, 0, UINTPTR_MAX, 0};
  for (size_t i = 0; i < map->capacity; i++) {
    if (map->keys[i]) ptrmap_put(&bigger, map->keys[i], map->values[i]);
  }
  free(map->keys);
  free(map->values);
  *map = bigger;
}

static void ptrmap_put(PtrMap *map, uintptr_t key, uintptr_t value) {
  if ((map->count + 1) * 2 > map->capacity) ptrmap_grow(map);
  size_t i = ptrmap_slot(map, key);
  while (map->keys[i] && map->keys[i] != key) i = (i + 1) & (map->capacity - 1);
  if (!map->keys[i]) map->count++;
  map->keys[i] = key;
  map->values[i] = value;
  if (key < map->min) map->min = key;
  if (key > map->max) map->max = key;
}

static uintptr_t ptrmap_get(const PtrMap *map, uintptr_t key) {
  if (!map->count || key < map->min || key > map->max) return 0;
  size_t i = ptrmap_slot(map, key);
  while (map->keys[i]) {
    if (map->keys[i] == key) return map->values[i];
    i = (i + 1) & (map->capacity - 1);
  }
  return 0;
}

static void ptrmap_clear(PtrMap *map) {
  free(map->keys);
  free(map->values);
  *map = (PtrMap){0};
  map->min = UINTPTR_MAX;
}

#pragma mark - Mach-O walking

typedef struct {
  const struct mach_header_64 *header;
  intptr_t slide;
  const char *path;
} Image;

typedef void (^SectionBlock)(const struct segment_command_64 *segment, const struct section_64 *section, uint32_t index);

static void each_section(const struct mach_header_64 *mh, SectionBlock block) {
  const uint8_t *cursor = (const uint8_t *)(mh + 1);
  uint32_t index = 0;
  for (uint32_t i = 0; i < mh->ncmds; i++) {
    const struct load_command *lc = (const struct load_command *)cursor;
    if (lc->cmd == LC_SEGMENT_64) {
      const struct segment_command_64 *segment = (const struct segment_command_64 *)lc;
      const struct section_64 *sections = (const struct section_64 *)(segment + 1);
      for (uint32_t s = 0; s < segment->nsects; s++) block(segment, &sections[s], ++index);
    }
    cursor += lc->cmdsize;
  }
}

static const struct segment_command_64 *find_segment(const struct mach_header_64 *mh, const char *name) {
  const uint8_t *cursor = (const uint8_t *)(mh + 1);
  for (uint32_t i = 0; i < mh->ncmds; i++) {
    const struct load_command *lc = (const struct load_command *)cursor;
    if (lc->cmd == LC_SEGMENT_64 && strncmp(((const struct segment_command_64 *)lc)->segname, name, 16) == 0) {
      return (const struct segment_command_64 *)lc;
    }
    cursor += lc->cmdsize;
  }
  return NULL;
}

static Image image_for_header(const struct mach_header_64 *mh) {
  Image image = {mh, 0, NULL};
  for (uint32_t i = 0; i < _dyld_image_count(); i++) {
    if ((const void *)_dyld_get_image_header(i) == (const void *)mh) {
      image.slide = _dyld_get_image_vmaddr_slide(i);
      image.path = _dyld_get_image_name(i);
    }
  }
  return image;
}

/// Calls `block` with each symbol `image` defines in a section, local or exported: its name (with
/// the leading underscore), its runtime address, whether it is exported, and whether it lies in
/// a code section. A Debug image keeps its local symbols, so private declarations are listed too.
static void each_symbol(Image image, void (^block)(const char *name, uintptr_t address, BOOL external, BOOL code)) {
  const struct mach_header_64 *mh = image.header;
  const struct segment_command_64 *linkedit = find_segment(mh, SEG_LINKEDIT);
  if (!linkedit) return;
  // Mach-O numbers sections 1...255 across all segments.
  BOOL *codeSections = calloc(256, sizeof(BOOL));
  each_section(mh, ^(const struct segment_command_64 *segment, const struct section_64 *section, uint32_t index) {
    if (index < 256) codeSections[index] = (section->flags & (S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS)) != 0;
  });
  uintptr_t linkeditBase = (uintptr_t)image.slide + linkedit->vmaddr - linkedit->fileoff;
  const uint8_t *cursor = (const uint8_t *)(mh + 1);
  for (uint32_t i = 0; i < mh->ncmds; i++) {
    const struct load_command *lc = (const struct load_command *)cursor;
    if (lc->cmd == LC_SYMTAB) {
      const struct symtab_command *symtab = (const struct symtab_command *)lc;
      const struct nlist_64 *symbols = (const struct nlist_64 *)(linkeditBase + symtab->symoff);
      const char *strings = (const char *)(linkeditBase + symtab->stroff);
      for (uint32_t s = 0; s < symtab->nsyms; s++) {
        const struct nlist_64 *nl = &symbols[s];
        if ((nl->n_type & N_STAB) || (nl->n_type & N_TYPE) != N_SECT || nl->n_value == 0) continue;
        BOOL external = (nl->n_type & N_EXT) && !(nl->n_type & N_PEXT);
        block(strings + nl->n_un.n_strx, (uintptr_t)image.slide + nl->n_value, external, codeSections[nl->n_sect]);
      }
    }
    cursor += lc->cmdsize;
  }
  free(codeSections);
}

static BOOL is_pointer_slot_section(const struct section_64 *section) {
  uint32_t type = section->flags & SECTION_TYPE;
  return type == S_NON_LAZY_SYMBOL_POINTERS || type == S_LAZY_SYMBOL_POINTERS ||
         strncmp(section->sectname, "__got", 16) == 0 || strncmp(section->sectname, "__auth_got", 16) == 0;
}

/// Rewrites every pointer-sized word that `map` knows in `image`'s data segments (or only its
/// pointer-slot sections), adding the count to `rewritten`. A writable page is written in place;
/// a read-only one (`__DATA_CONST` after fixups) gets a private copy for the writes and its
/// protection back after. Returns the failure, or nil.
static NSString *rewrite_pointers(Image image, const PtrMap *map, BOOL slotsOnly, NSUInteger *rewritten) {
  if (!map->count) return nil;
  __block NSString *failure = nil;
  each_section(image.header, ^(const struct segment_command_64 *segment, const struct section_64 *section, uint32_t index) {
    if (failure) return;
    if (strncmp(segment->segname, "__DATA", 6) != 0 && strncmp(segment->segname, "__AUTH", 6) != 0) return;
    uint32_t type = section->flags & SECTION_TYPE;
    if (type == S_ZEROFILL || type == S_GB_ZEROFILL || type == S_THREAD_LOCAL_ZEROFILL) return;
    if (slotsOnly && !is_pointer_slot_section(section)) return;
    uintptr_t start = ((uintptr_t)image.slide + section->addr + 7) & ~(uintptr_t)7;
    uintptr_t end = (uintptr_t)image.slide + section->addr + section->size;
    vm_address_t page = start & ~(vm_address_t)(vm_page_size - 1);
    BOOL checked = NO;
    vm_prot_t restore = 0;
    for (uintptr_t p = start; p + sizeof(uintptr_t) <= end; p += sizeof(uintptr_t)) {
      uintptr_t replacement = ptrmap_get(map, *(const uintptr_t *)p);
      if (!replacement) continue;
      if (!checked) {
        checked = YES;
        vm_address_t region = page;
        vm_size_t regionSize = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(mach_task_self(), &region, &regionSize, VM_REGION_BASIC_INFO_64,
                                        (vm_region_info_t)&info, &count, &object);
        if (kr != KERN_SUCCESS) {
          failure = [NSString stringWithFormat:@"vm_region %s,%s failed (%d)", segment->segname, section->sectname, kr];
          return;
        }
        if (!(info.protection & VM_PROT_WRITE)) {
          kr = vm_protect(mach_task_self(), page, end - page, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
          if (kr != KERN_SUCCESS) {
            failure = [NSString stringWithFormat:@"vm_protect %s,%s failed (%d)", segment->segname, section->sectname, kr];
            return;
          }
          restore = info.protection;
        }
      }
      *(uintptr_t *)p = replacement;
      (*rewritten)++;
    }
    if (restore) vm_protect(mach_task_self(), page, end - page, false, restore);
  });
  return failure;
}

#pragma mark - Swift descriptors

static uint32_t u32(const uint8_t *base, size_t offset) {
  uint32_t value;
  memcpy(&value, base + offset, sizeof(value));
  return value;
}

/// The target of a 32-bit relative pointer at `field`, or NULL.
static const uint8_t *rel_direct(const uint8_t *field) {
  int32_t offset;
  memcpy(&offset, field, sizeof(offset));
  return offset ? field + offset : NULL;
}

/// The target of a relative pointer whose low bit marks an indirection through a pointer slot.
static const uint8_t *rel_indirectable(const uint8_t *field) {
  int32_t offset;
  memcpy(&offset, field, sizeof(offset));
  if (!offset) return NULL;
  const uint8_t *target = field + (offset & ~1);
  return (offset & 1) ? *(const uint8_t *const *)target : target;
}

enum { KindModule = 0, KindExtension = 1, KindAnonymous = 2, KindProtocol = 3, KindOpaque = 4,
       KindClass = 16, KindStruct = 17, KindEnum = 18 };

static void append_mangled(NSMutableString *out, const uint8_t *name, int depth);

/// A context descriptor as an image-independent path (`module.Type.Nested`), so a symbolic
/// reference into the app and one into a reload compare equal when they name the same type.
static void append_context(NSMutableString *out, const uint8_t *descriptor, int depth) {
  if (!descriptor || depth > 24) {
    [out appendString:@"?"];
    return;
  }
  uint32_t flags = u32(descriptor, 0);
  uint32_t kind = flags & 0x1f;
  const uint8_t *parent = kind == KindModule ? NULL : rel_indirectable(descriptor + 4);
  if (parent) {
    append_context(out, parent, depth + 1);
    [out appendString:@"."];
  }
  switch (kind) {
    case KindModule:
    case KindProtocol:
    case KindClass:
    case KindStruct:
    case KindEnum: {
      const uint8_t *name = rel_direct(descriptor + 8);
      [out appendFormat:@"%u:%s", kind, name ? (const char *)name : "?"];
      break;
    }
    case KindExtension:
      [out appendString:@"ext("];
      append_mangled(out, rel_direct(descriptor + 8), depth + 1);
      [out appendString:@")"];
      break;
    default:
      [out appendFormat:@"k%u", kind];
  }
}

/// A mangled type name with each symbolic reference replaced by the path of what it names.
static void append_mangled(NSMutableString *out, const uint8_t *name, int depth) {
  if (!name) {
    [out appendString:@"-"];
    return;
  }
  const uint8_t *p = name;
  while (*p) {
    uint8_t c = *p;
    if (c >= 0x01 && c <= 0x17) {
      const uint8_t *target = rel_direct(p + 1);
      if (c == 0x02 && target) target = *(const uint8_t *const *)target;
      if (c == 0x01 || c == 0x02) {
        [out appendString:@"<"];
        append_context(out, target, depth + 1);
        [out appendString:@">"];
      } else {
        [out appendFormat:@"<ref%u>", c];
      }
      p += 5;
    } else if (c >= 0x18 && c <= 0x1f) {
      [out appendFormat:@"<abs%u>", c];
      p += 1 + sizeof(void *);
    } else {
      [out appendFormat:@"%c", c];
      p++;
    }
  }
}

static NSString *mangled(const uint8_t *name) {
  NSMutableString *out = [NSMutableString string];
  append_mangled(out, name, 0);
  return out;
}

/// A type descriptor's stored properties or enum cases: `name: mangled type` each, in order.
static NSArray<NSString *> *field_records(const uint8_t *descriptor) {
  const uint8_t *fields = rel_direct(descriptor + 16);
  if (!fields) return @[];
  uint16_t recordSize;
  memcpy(&recordSize, fields + 10, sizeof(recordSize));
  uint32_t count = u32(fields, 12);
  NSMutableArray<NSString *> *records = [NSMutableArray arrayWithCapacity:count];
  for (uint32_t i = 0; i < count; i++) {
    const uint8_t *record = fields + 16 + (size_t)i * recordSize;
    const uint8_t *fieldName = rel_direct(record + 8);
    [records addObject:[NSString stringWithFormat:@"%s: %@ (%u)", fieldName ? (const char *)fieldName : "?",
                                                  mangled(rel_direct(record + 4)), u32(record, 0)]];
  }
  return records;
}

static NSString *names_only(NSArray<NSString *> *records) {
  NSMutableArray<NSString *> *names = [NSMutableArray array];
  for (NSString *record in records) [names addObject:[record componentsSeparatedByString:@":"].firstObject];
  return names.count ? [names componentsJoinedByString:@", "] : @"none";
}

/// Why a type the reload defines no longer matches the app's descriptor of it, or nil.
static NSString *descriptor_change(const uint8_t *app, const uint8_t *fresh) {
  uint32_t flags = u32(app, 0);
  if (flags != u32(fresh, 0)) return [NSString stringWithFormat:@"descriptor flags %#x→%#x", flags, u32(fresh, 0)];
  uint32_t kind = flags & 0x1f;
  if (kind == KindProtocol) {
    if (u32(app, 12) != u32(fresh, 12) || u32(app, 16) != u32(fresh, 16)) {
      return [NSString stringWithFormat:@"requirements %u→%u", u32(app, 16), u32(fresh, 16)];
    }
    return nil;
  }
  if (kind == KindEnum && (u32(app, 20) != u32(fresh, 20) || u32(app, 24) != u32(fresh, 24))) {
    return [NSString stringWithFormat:@"enum cases changed (%u→%u with payload, %u→%u without)", u32(app, 20) & 0xffffff,
                                      u32(fresh, 20) & 0xffffff, u32(app, 24), u32(fresh, 24)];
  }
  if (kind == KindStruct && (u32(app, 20) != u32(fresh, 20) || u32(app, 24) != u32(fresh, 24))) {
    return [NSString stringWithFormat:@"stored properties %u→%u", u32(app, 20), u32(fresh, 20)];
  }
  if (kind == KindClass) {
    NSString *oldSuper = mangled(rel_direct(app + 20)), *newSuper = mangled(rel_direct(fresh + 20));
    if (![oldSuper isEqualToString:newSuper]) return @"superclass changed";
    BOOL resilientSuperclass = (flags >> 16) & (1u << 13);
    for (size_t offset = resilientSuperclass ? 28 : 24; offset <= 40; offset += 4) {
      if (u32(app, offset) != u32(fresh, offset)) return @"class layout changed (metadata bounds, members or fields)";
    }
  }
  NSArray<NSString *> *oldFields = field_records(app), *newFields = field_records(fresh);
  if (![oldFields isEqualToArray:newFields]) {
    NSString *what = kind == KindEnum ? @"cases" : @"stored properties";
    if (oldFields.count == newFields.count) {
      for (NSUInteger i = 0; i < oldFields.count; i++) {
        if ([oldFields[i] isEqualToString:newFields[i]]) continue;
        NSString *oldName = [oldFields[i] componentsSeparatedByString:@":"].firstObject;
        NSString *newName = [newFields[i] componentsSeparatedByString:@":"].firstObject;
        if ([oldName isEqualToString:newName]) return [NSString stringWithFormat:@"`%@` changed its type or let/var", newName];
      }
    }
    return [NSString stringWithFormat:@"%@ changed (%@ → %@)", what, names_only(oldFields), names_only(newFields)];
  }
  return nil;
}

/// The underlying types of an opaque result type (`some View`), each as a mangled path.
static NSString *opaque_underlying_types(const uint8_t *descriptor) {
  uint32_t flags = u32(descriptor, 0);
  uint32_t underlying = flags >> 16;
  const uint8_t *cursor = descriptor + 8;
  if (flags & 0x80) {  // generic: GenericContextDescriptorHeader, params, requirements
    uint16_t params, requirements, genericFlags;
    memcpy(&params, cursor, 2);
    memcpy(&requirements, cursor + 2, 2);
    memcpy(&genericFlags, cursor + 6, 2);
    if (genericFlags) return nil;  // packs, inverted protocols or values: not read here
    cursor += 8 + ((params + 3) & ~3u) + (size_t)requirements * 12;
  }
  NSMutableArray<NSString *> *types = [NSMutableArray array];
  for (uint32_t i = 0; i < underlying; i++) [types addObject:mangled(rel_direct(cursor + i * 4))];
  return [types componentsJoinedByString:@" | "];
}

#pragma mark - Engine state

static NSString *gInbox;
static NSString *gEventLog;
static NSString *gNonce;
static Image gApp;
static void *gAppHandle;
static NSMutableArray<NSValue *> *gReloads;            // Image of each loaded reload dylib
static NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *gHistory; // symbol -> every address it had
static PtrMap gForward;                                 // every old address -> current address
static NSInteger gLastSeq;
static dispatch_source_t gInboxSource;
static UIWindow *gPillWindow;

/// The app image's symbols a reload is checked against, read once: its local Swift symbols by
/// name, and its type and protocol descriptors and method descriptors by address.
typedef struct {
  uintptr_t address;
  const char *name;
} Symbol;
static NSMapTable *gAppLocals;  // C string name -> address | 1 when code
static Symbol *gAppDescriptors;
static size_t gAppDescriptorCount;
static Symbol *gAppMethods;
static size_t gAppMethodCount;
static NSMutableSet<NSNumber *> *gAppVtableAncestors;  // class descriptors a runtime-built class copies its vtable from

static double now_ms(void) {
  return [NSDate date].timeIntervalSince1970 * 1000.0;
}

/// A duration in milliseconds, one decimal, as JSON prints it.
static NSNumber *ms(double value) {
  return [NSDecimalNumber decimalNumberWithString:[NSString stringWithFormat:@"%.1f", value]];
}

static void append_event(NSDictionary *event) {
  if (!gEventLog) return;
  NSData *json = [NSJSONSerialization dataWithJSONObject:event options:NSJSONWritingSortedKeys error:nil];
  if (!json) return;
  NSMutableData *line = [json mutableCopy];
  [line appendBytes:"\n" length:1];
  FILE *file = fopen(gEventLog.fileSystemRepresentation, "a");
  if (!file) return;
  fwrite(line.bytes, 1, line.length, file);
  fclose(file);
}

/// The image holding the app's Swift code: Xcode's Debug `<App>.debug.dylib` when it exists,
/// else the main executable.
static void find_app_image(void) {
  const struct mach_header_64 *main = (const struct mach_header_64 *)_dyld_get_image_header(0);
  gApp = image_for_header(main);
  for (uint32_t i = 0; i < _dyld_image_count(); i++) {
    const char *name = _dyld_get_image_name(i);
    if (name && strstr(name, ".debug.dylib") && strstr(name, ".app/")) {
      gApp = image_for_header((const struct mach_header_64 *)_dyld_get_image_header(i));
      break;
    }
  }
  gAppHandle = dlopen(gApp.path, RTLD_NOLOAD | RTLD_NOW);
}

static BOOL has_suffix(const char *name, const char *suffix) {
  size_t length = strlen(name), suffixLength = strlen(suffix);
  return length > suffixLength && strcmp(name + length - suffixLength, suffix) == 0;
}

static BOOL is_swift(const char *name) {
  return strncmp(name, "_$s", 3) == 0;
}

/// Nominal type (`Mn`) and protocol (`Mp`) descriptors: method descriptors (`Tq`) sit inside them.
static BOOL is_owner_descriptor(const char *name) {
  return has_suffix(name, "Mn") || has_suffix(name, "Mp");
}

static int compare_symbols(const void *a, const void *b) {
  uintptr_t x = ((const Symbol *)a)->address, y = ((const Symbol *)b)->address;
  return x < y ? -1 : x > y;
}

/// The app's descriptor symbol at `address`, or NULL.
static const Symbol *app_descriptor_at(uintptr_t address) {
  Symbol key = {address, NULL};
  return bsearch(&key, gAppDescriptors, gAppDescriptorCount, sizeof(Symbol), compare_symbols);
}

/// True for a class whose metadata the runtime builds on the heap: generic, or with a superclass
/// from another module whose size is known only at run time (`UIHostingController<…>`). Its
/// vtable is a heap copy, so a reload's rewrite of the app's data segments never reaches it.
static BOOL is_runtime_built_class(const uint8_t *descriptor) {
  uint32_t flags = u32(descriptor, 0);
  return (flags & 0x1f) == KindClass && ((flags & 0x80) || ((flags >> 16) & (1u << 13)));
}

/// The descriptor of a class's superclass when it is a Swift type named by symbolic reference.
static const uint8_t *superclass_descriptor(const uint8_t *descriptor) {
  const uint8_t *name = rel_direct(descriptor + 20);
  if (!name || (name[0] != 0x01 && name[0] != 0x02)) return NULL;
  const uint8_t *target = rel_direct(name + 1);
  if (name[0] == 0x02 && target) target = *(const uint8_t *const *)target;
  return target;
}

static void load_app_symbols(void) {
  if (gAppLocals) return;
  NSPointerFunctionsOptions cString = NSPointerFunctionsCStringPersonality | NSPointerFunctionsOpaqueMemory;
  gAppLocals = [[NSMapTable alloc] initWithKeyOptions:cString
                                         valueOptions:NSPointerFunctionsOpaquePersonality | NSPointerFunctionsOpaqueMemory
                                             capacity:1 << 16];
  __block size_t descriptorCapacity = 1 << 14, methodCapacity = 1 << 14;
  gAppDescriptors = malloc(descriptorCapacity * sizeof(Symbol));
  gAppMethods = malloc(methodCapacity * sizeof(Symbol));
  each_symbol(gApp, ^(const char *name, uintptr_t address, BOOL external, BOOL code) {
    if (!is_swift(name)) return;
    if (!external) NSMapInsert(gAppLocals, name, (void *)(address | (code ? 1 : 0)));
    if (is_owner_descriptor(name)) {
      if (gAppDescriptorCount == descriptorCapacity) gAppDescriptors = realloc(gAppDescriptors, (descriptorCapacity *= 2) * sizeof(Symbol));
      gAppDescriptors[gAppDescriptorCount++] = (Symbol){address, name};
    } else if (has_suffix(name, "Tq")) {
      if (gAppMethodCount == methodCapacity) gAppMethods = realloc(gAppMethods, (methodCapacity *= 2) * sizeof(Symbol));
      gAppMethods[gAppMethodCount++] = (Symbol){address, name};
    }
  });
  qsort(gAppDescriptors, gAppDescriptorCount, sizeof(Symbol), compare_symbols);
  qsort(gAppMethods, gAppMethodCount, sizeof(Symbol), compare_symbols);
  // A runtime-built class copies its ancestors' vtable entries when its metadata is built: a
  // reload of an ancestor's method would leave that copy on the old body.
  gAppVtableAncestors = [NSMutableSet set];
  for (size_t i = 0; i < gAppDescriptorCount; i++) {
    const uint8_t *descriptor = (const uint8_t *)gAppDescriptors[i].address;
    if (!is_runtime_built_class(descriptor)) continue;
    for (const uint8_t *ancestor = superclass_descriptor(descriptor);
         ancestor && app_descriptor_at((uintptr_t)ancestor) && ![gAppVtableAncestors containsObject:@((uintptr_t)ancestor)];
         ancestor = superclass_descriptor(ancestor)) {
      [gAppVtableAncestors addObject:@((uintptr_t)ancestor)];
    }
  }
}

/// The method descriptors (`Tq`) inside the descriptor at `owner`, in vtable or requirement order.
static NSArray<NSString *> *methods_in(const Symbol *descriptors, size_t descriptorCount, const Symbol *methods,
                                       size_t methodCount, uintptr_t owner) {
  uintptr_t next = UINTPTR_MAX;
  size_t lo = 0, hi = descriptorCount;
  while (lo < hi) {
    size_t mid = (lo + hi) / 2;
    if (descriptors[mid].address <= owner) lo = mid + 1;
    else hi = mid;
  }
  if (lo < descriptorCount) next = descriptors[lo].address;
  NSMutableArray<NSString *> *names = [NSMutableArray array];
  lo = 0, hi = methodCount;
  while (lo < hi) {
    size_t mid = (lo + hi) / 2;
    if (methods[mid].address < owner) lo = mid + 1;
    else hi = mid;
  }
  for (size_t i = lo; i < methodCount && methods[i].address < next; i++) [names addObject:@(methods[i].name)];
  return names;
}

/// Swift functions whose result must keep its identity across reloads: type metadata accessors
/// (`Ma`), global and static storage addressors (`vau`), lazy witness table accessors (`Wl`),
/// and one-time initializers (`WZ`).
static BOOL is_identity_function(const char *name) {
  return is_swift(name) && (has_suffix(name, "Ma") || has_suffix(name, "vau") || has_suffix(name, "Wl") || has_suffix(name, "WZ"));
}

/// True when `name` is a closure or something inside one (`fU_`, `fU0_`, `fu_`, ...): closures are
/// numbered by position, so the same name can be a different closure after an edit.
static BOOL is_closure(const char *name) {
  for (const char *p = name; (p = strchr(p, 'f')); p++) {
    if (p[1] != 'U' && p[1] != 'u') continue;
    const char *q = p + 2;
    while (isdigit((unsigned char)*q)) q++;
    if (*q == '_') return YES;
  }
  return NO;
}

/// The ObjC classes `image` defines, from its `__objc_classlist`.
static NSArray<Class> *objc_classes(Image image) {
  NSMutableArray<Class> *classes = [NSMutableArray array];
  each_section(image.header, ^(const struct segment_command_64 *segment, const struct section_64 *section, uint32_t index) {
    if (strncmp(section->sectname, "__objc_classlist", 16) != 0) return;
    void *const *list = (void *const *)((uintptr_t)image.slide + section->addr);
    for (size_t i = 0; i < section->size / sizeof(void *); i++) [classes addObject:(__bridge Class)list[i]];
  });
  return classes;
}

/// Points the app's ObjC methods of `newClass`'s counterpart at `newClass`'s implementations,
/// and adds the ones the new code added (an `@objc` override such as `layoutSubviews`).
static NSUInteger replace_objc_methods(Class newClass, Class appClass) {
  NSUInteger replaced = 0;
  unsigned newCount = 0, appCount = 0;
  Method *newMethods = class_copyMethodList(newClass, &newCount);
  Method *appMethods = class_copyMethodList(appClass, &appCount);
  for (unsigned i = 0; i < newCount; i++) {
    SEL selector = method_getName(newMethods[i]);
    IMP imp = method_getImplementation(newMethods[i]);
    BOOL found = NO;
    for (unsigned j = 0; j < appCount && !found; j++) {
      if (method_getName(appMethods[j]) != selector) continue;
      found = YES;
      if (method_getImplementation(appMethods[j]) != imp) {
        method_setImplementation(appMethods[j], imp);
        replaced++;
      }
    }
    if (!found && class_addMethod(appClass, selector, imp, method_getTypeEncoding(newMethods[i]))) replaced++;
  }
  free(newMethods);
  free(appMethods);
  return replaced;
}

#pragma mark - Screen refresh

/// True when `source` is a diffable data source (ObjC's, or Swift's generic one, which is a
/// different class): those take reconfigures only through their own snapshots.
static BOOL is_diffable(id source) {
  for (Class cls = [source class]; cls; cls = class_getSuperclass(cls)) {
    if ([NSStringFromClass(cls) containsString:@"DiffableDataSource"]) return YES;
  }
  return NO;
}

/// Reruns the cell configuration of the rows on screen. A diffable list reloads from its
/// current snapshot (its own models keep the state); any other list reconfigures its rows.
static void reconfigure_visible_rows(UIView *view) {
  if ([view isKindOfClass:UICollectionView.class]) {
    UICollectionView *collection = (UICollectionView *)view;
    NSArray<NSIndexPath *> *visible = collection.indexPathsForVisibleItems;
    if (!visible.count) return;
    if (is_diffable(collection.dataSource)) [collection reloadData];
    else [collection reconfigureItemsAtIndexPaths:visible];
  } else if ([view isKindOfClass:UITableView.class]) {
    UITableView *table = (UITableView *)view;
    NSArray<NSIndexPath *> *visible = table.indexPathsForVisibleRows;
    if (!visible.count) return;
    if (is_diffable(table.dataSource)) [table reloadData];
    else [table reconfigureRowsAtIndexPaths:visible];
  }
}

/// The object an ivar named `name` of `object` (or its superclasses) holds. Swift classes list
/// their stored properties as ivars too.
static void *ivar_pointer(void *object, const char *name) {
  if (!object) return NULL;
  for (Class cls = object_getClass((__bridge id)object); cls; cls = class_getSuperclass(cls)) {
    Ivar ivar = class_getInstanceVariable(cls, name);
    if (ivar) return *(void **)((uint8_t *)object + ivar_getOffset(ivar));
  }
  return NULL;
}

/// True for SwiftUI's hosting views: an instance of the generic `_UIHostingView<Content>` (whose
/// classes the runtime makes, so they sit in no image) or of a SwiftUI class named `…HostingView`
/// (found with dladdr), or a subclass of either.
static BOOL is_hosting_view(Class cls) {
  for (; cls; cls = class_getSuperclass(cls)) {
    const char *name = class_getName(cls);
    if (strncmp(name, "_TtGC7SwiftUI14_UIHostingView", 29) == 0) return YES;
    Dl_info info;
    if (strstr(name, "HostingView") && dladdr((__bridge void *)cls, &info) && info.dli_fname &&
        (strstr(info.dli_fname, "/SwiftUI.framework/") || strstr(info.dli_fname, "/SwiftUICore.framework/"))) {
      return YES;
    }
  }
  return NO;
}

/// SwiftUI reevaluates a view only when its inputs change, so a reloaded `body` would wait for
/// the next state change. Marks every value of a hosting view's attribute graph as stale
/// (AttributeGraph's AGGraphInvalidateAllValues, private API, simulator Debug only) so the next
/// update reruns every `body` with the new code; state lives in inputs, which stay. The graph is
/// `_UIHostingView._base.viewGraph.viewGraph.data`, found by ivar name. Returns NO when the
/// view is a hosting view this could not refresh.
static BOOL refresh_swiftui(UIView *view, NSUInteger *refreshed) {
  if (!is_hosting_view(view.class)) return YES;
  typedef void (*InvalidateAll)(void *graph);
  static InvalidateAll invalidateAll;
  if (!invalidateAll) invalidateAll = (InvalidateAll)dlsym(RTLD_DEFAULT, "AGGraphInvalidateAllValues");
  void *viewGraph = ivar_pointer(ivar_pointer(ivar_pointer((__bridge void *)view, "_base"), "viewGraph"), "viewGraph");
  void *graph = ivar_pointer(viewGraph, "data");
  if (!invalidateAll || !graph || strcmp(object_getClassName((__bridge id)graph), "__NSCFType") != 0) return NO;
  invalidateAll(graph);
  (*refreshed)++;
  return YES;
}

static void refresh_view(UIView *view, NSUInteger *swiftUIRefreshed, NSUInteger *swiftUIMissed) {
  if (!refresh_swiftui(view, swiftUIRefreshed)) (*swiftUIMissed)++;
  reconfigure_visible_rows(view);
  if ([view respondsToSelector:@selector(setNeedsUpdateProperties)]) [view setNeedsUpdateProperties];
  if ([view respondsToSelector:@selector(setNeedsUpdateConfiguration)]) {
    [(id)view setNeedsUpdateConfiguration];
  }
  [view setNeedsLayout];
  [view setNeedsDisplay];
  for (UIView *subview in view.subviews) refresh_view(subview, swiftUIRefreshed, swiftUIMissed);
}

static void refresh_controller(UIViewController *controller) {
  if (!controller) return;
  if ([controller respondsToSelector:@selector(setNeedsUpdateProperties)]) [controller setNeedsUpdateProperties];
  if (controller.isViewLoaded) [controller.view setNeedsLayout];
  for (UIViewController *child in controller.childViewControllers) refresh_controller(child);
  if (controller.presentedViewController.presentingViewController == controller) {
    refresh_controller(controller.presentedViewController);
  }
}

static NSArray<UIWindow *> *app_windows(void) {
  NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if (![scene isKindOfClass:UIWindowScene.class]) continue;
    for (UIWindow *window in ((UIWindowScene *)scene).windows) {
      if (window != gPillWindow) [windows addObject:window];
    }
  }
  return windows;
}

/// Reruns the visible screen's UIKit update passes and SwiftUI bodies. Returns the SwiftUI
/// hosting views refreshed and missed.
static NSDictionary *refresh_screen(void) {
  NSUInteger refreshed = 0, missed = 0;
  for (UIWindow *window in app_windows()) {
    refresh_controller(window.rootViewController);
    refresh_view(window, &refreshed, &missed);
    [window layoutIfNeeded];
  }
  return @{@"swiftUIRefreshed" : @(refreshed), @"swiftUIMissed" : @(missed)};
}

static void show_pill(NSString *text, BOOL failed) {
  UIWindowScene *scene = nil;
  for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
    if ([candidate isKindOfClass:UIWindowScene.class] && candidate.activationState == UISceneActivationStateForegroundActive) {
      scene = (UIWindowScene *)candidate;
      break;
    }
  }
  if (!scene) return;
  if (!gPillWindow || gPillWindow.windowScene != scene) {
    gPillWindow = [[UIWindow alloc] initWithWindowScene:scene];
    gPillWindow.windowLevel = UIWindowLevelAlert + 10;
    gPillWindow.userInteractionEnabled = NO;
    gPillWindow.backgroundColor = UIColor.clearColor;
    gPillWindow.rootViewController = [UIViewController new];
    gPillWindow.rootViewController.view.backgroundColor = UIColor.clearColor;
    gPillWindow.accessibilityElementsHidden = YES;
  }
  UIView *root = gPillWindow.rootViewController.view;
  for (UIView *old in root.subviews) [old removeFromSuperview];
  UILabel *label = [UILabel new];
  label.text = text;
  label.numberOfLines = 5;
  label.lineBreakMode = NSLineBreakByTruncatingTail;
  label.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightSemibold];
  label.textColor = UIColor.whiteColor;
  label.textAlignment = NSTextAlignmentCenter;
  label.backgroundColor = failed ? [UIColor colorWithRed:0.75 green:0.15 blue:0.15 alpha:0.92]
                                 : [UIColor colorWithRed:0.10 green:0.45 blue:0.25 alpha:0.92];
  label.layer.cornerRadius = 14;
  label.layer.masksToBounds = YES;
  CGFloat width = MIN(root.bounds.size.width - 24, 480);
  CGSize size = [label sizeThatFits:CGSizeMake(width - 24, CGFLOAT_MAX)];
  CGFloat height = MAX(28, size.height + 12);
  CGFloat pillWidth = MIN(width, size.width + 28);
  label.frame = CGRectMake((root.bounds.size.width - pillWidth) / 2, scene.statusBarManager.statusBarFrame.size.height + 4,
                           pillWidth, height);
  [root addSubview:label];
  gPillWindow.hidden = NO;
  static NSUInteger generation = 0;
  NSUInteger mine = ++generation;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((failed ? 8.0 : 2.5) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    if (generation == mine) gPillWindow.hidden = YES;
  });
}

#pragma mark - Reload

/// A Swift symbol's readable name through the Swift runtime's swift_demangle, else the symbol,
/// without the kind of record it is (`nominal type descriptor for`, `method descriptor for`, ...).
static NSString *demangled(const char *symbol) {
  typedef char *(*Demangle)(const char *, size_t, char *, size_t *, uint32_t);
  static Demangle demangle;
  if (!demangle) demangle = (Demangle)dlsym(RTLD_DEFAULT, "swift_demangle");
  char *readable = demangle ? demangle(symbol, strlen(symbol), NULL, NULL, 0) : NULL;
  NSString *result = readable ? @(readable) : @(symbol);
  free(readable);
  for (NSString *kind in @[ @"nominal type descriptor for ", @"protocol descriptor for ", @"method descriptor for ",
                            @"async function pointer to ", @"type metadata accessor for ", @"type metadata for ",
                            @"opaque type descriptor for ", @"one-time initialization token for " ]) {
    if ([result hasPrefix:kind]) result = [result substringFromIndex:kind.length];
  }
  return [result stringByReplacingOccurrencesOfString:@".unsafeMutableAddressor" withString:@""];
}

/// Up to four distinct readable names, then a count of the rest.
static NSString *name_list(NSArray<NSString *> *symbols) {
  NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
  for (NSString *symbol in symbols) [names addObject:demangled(symbol.UTF8String + 1)];
  if (names.count <= 4) return [names.array componentsJoinedByString:@"; "];
  return [NSString stringWithFormat:@"%@; %lu more", [[names.array subarrayWithRange:NSMakeRange(0, 4)] componentsJoinedByString:@"; "],
                                    (unsigned long)(names.count - 4)];
}

/// Size checks, cheap and on top of the descriptor checks: class instance and metadata size, and
/// value-type size from the value witness table. A size of 0 is metadata the runtime lays out
/// on first use, which the reload's never gets: only the descriptors judge those.
static NSString *size_change(const char *name, const uint8_t *original, const uint8_t *fresh) {
  if (has_suffix(name, "CN")) {
    // Swift class metadata (ObjC interop): instanceSize at +48, classSize at +56.
    uint32_t oldInstance = u32(original, 48), newInstance = u32(fresh, 48);
    uint32_t oldClass = u32(original, 56), newClass = u32(fresh, 56);
    if (!oldInstance || !newInstance) return nil;
    if (oldInstance != newInstance || oldClass != newClass) {
      return [NSString stringWithFormat:@"%@ changed shape (instance %u→%u bytes, metadata %u→%u bytes)",
                                        demangled(name + 1), oldInstance, newInstance, oldClass, newClass];
    }
  } else if (has_suffix(name, "VN") || has_suffix(name, "ON")) {
    // Value metadata: the value witness table sits just before it; size at +64.
    const uint8_t *oldWitnesses = *(const uint8_t *const *)(original - 8);
    const uint8_t *newWitnesses = *(const uint8_t *const *)(fresh - 8);
    size_t oldSize = *(const size_t *)(oldWitnesses + 64), newSize = *(const size_t *)(newWitnesses + 64);
    if (oldSize && newSize && oldSize != newSize) return [NSString stringWithFormat:@"%@ changed size (%zu→%zu bytes)", demangled(name + 1), oldSize, newSize];
  }
  return nil;
}

/// Why the new image cannot run as one with the app, one reason per problem; empty when it can.
/// Adds to `duplicatedTypes` the structs, enums and protocols it defines that the app has: the new
/// code reaches its own copy of their metadata or descriptor, not the app's.
static NSArray<NSString *> *refusals(Image image, NSMutableArray<NSString *> *duplicatedTypes) {
  load_app_symbols();
  NSMutableArray<NSString *> *async = [NSMutableArray array];
  NSMutableArray<NSString *> *reasons = [NSMutableArray array];
  __block size_t descriptorCount = 0, methodCount = 0;
  __block Symbol *descriptors = malloc(256 * sizeof(Symbol)), *methods = malloc(256 * sizeof(Symbol));
  __block size_t descriptorCapacity = 256, methodCapacity = 256;
  NSMutableArray<NSValue *> *opaque = [NSMutableArray array];
  each_symbol(image, ^(const char *name, uintptr_t address, BOOL external, BOOL code) {
    if (!is_swift(name)) return;
    if (external && has_suffix(name, "Tu") && dlsym(gAppHandle, name + 1)) [async addObject:@(name)];
    if (is_owner_descriptor(name)) {
      if (descriptorCount == descriptorCapacity) descriptors = realloc(descriptors, (descriptorCapacity *= 2) * sizeof(Symbol));
      descriptors[descriptorCount++] = (Symbol){address, name};
    } else if (has_suffix(name, "Tq")) {
      if (methodCount == methodCapacity) methods = realloc(methods, (methodCapacity *= 2) * sizeof(Symbol));
      methods[methodCount++] = (Symbol){address, name};
    } else if (external && has_suffix(name, "MQ")) {
      Symbol symbol = {address, name};
      [opaque addObject:[NSValue valueWithBytes:&symbol objCType:@encode(Symbol)]];
    } else if (external && !code) {
      const uint8_t *original = dlsym(gAppHandle, name + 1);
      NSString *change = original ? size_change(name, original, (const uint8_t *)address) : nil;
      if (change) [reasons addObject:change];
    }
  });
  qsort(descriptors, descriptorCount, sizeof(Symbol), compare_symbols);
  qsort(methods, methodCount, sizeof(Symbol), compare_symbols);
  if (async.count) [reasons addObject:[NSString stringWithFormat:@"async functions do not reload (%@)", name_list(async)]];
  for (size_t i = 0; i < descriptorCount; i++) {
    const char *name = descriptors[i].name;
    const uint8_t *original = dlsym(gAppHandle, name + 1);
    if (!original) {
      uintptr_t local = (uintptr_t)NSMapGet(gAppLocals, name);
      original = local ? (const uint8_t *)local : NULL;
    }
    if (!original) continue;  // a new type
    uint32_t kind = u32(original, 0) & 0x1f;
    // Imported C types (`$sSo`) are uniqued by the runtime, so only the app's own are duplicated.
    // A caseless enum is a namespace: no value of it exists to compare.
    BOOL caseless = kind == KindEnum && (u32(original, 20) & 0xffffff) == 0 && u32(original, 24) == 0;
    if ((kind == KindStruct || kind == KindEnum || kind == KindProtocol) && !caseless && strncmp(name, "_$sSo", 5) != 0) {
      [duplicatedTypes addObject:demangled(name + 1)];
    }
    if (is_runtime_built_class(original)) {
      [reasons addObject:[NSString stringWithFormat:@"%@: the runtime builds this class's vtable (generic, or a resilient superclass), so new methods would not reach it",
                                                    demangled(name + 1)]];
      continue;
    }
    if ([gAppVtableAncestors containsObject:@((uintptr_t)original)]) {
      [reasons addObject:[NSString stringWithFormat:@"%@: a generic subclass copied its vtable at run time, so new methods would not reach it",
                                                    demangled(name + 1)]];
      continue;
    }
    NSString *change = descriptor_change(original, (const uint8_t *)descriptors[i].address);
    if (change) {
      [reasons addObject:[NSString stringWithFormat:@"%@: %@", demangled(name + 1), change]];
      continue;
    }
    NSArray<NSString *> *oldMethods = methods_in(gAppDescriptors, gAppDescriptorCount, gAppMethods, gAppMethodCount, (uintptr_t)original);
    NSArray<NSString *> *newMethods = methods_in(descriptors, descriptorCount, methods, methodCount, descriptors[i].address);
    if (![oldMethods isEqualToArray:newMethods]) {
      NSMutableArray *added = [newMethods mutableCopy], *missing = [oldMethods mutableCopy];
      [added removeObjectsInArray:oldMethods];
      [missing removeObjectsInArray:newMethods];
      NSString *detail = added.count || missing.count
                             ? [NSString stringWithFormat:@"added: %@; removed: %@", added.count ? name_list(added) : @"none",
                                                          missing.count ? name_list(missing) : @"none"]
                             : @"reordered";
      [reasons addObject:[NSString stringWithFormat:@"%@: methods or requirements changed (%@)", demangled(name + 1), detail]];
    }
  }
  for (NSValue *value in opaque) {
    Symbol symbol;
    [value getValue:&symbol size:sizeof(symbol)];
    const uint8_t *original = dlsym(gAppHandle, symbol.name + 1);
    if (!original) continue;
    NSString *before = opaque_underlying_types(original), *after = opaque_underlying_types((const uint8_t *)symbol.address);
    if (!before || !after || ![before isEqualToString:after]) {
      NSString *owner = [[demangled(symbol.name + 1) stringByReplacingOccurrencesOfString:@"<<opaque return type of " withString:@""]
          stringByReplacingOccurrencesOfString:@" : some>>" withString:@""];
      [reasons addObject:[NSString stringWithFormat:@"the `some` result type of %@ changed", owner]];
    }
  }
  free(descriptors);
  free(methods);
  return reasons;
}

/// Loads one recompiled dylib and, unless it is refused, repoints the app at it. Returns the event fields.
static NSDictionary *load_reload(NSString *dylibPath) {
  double started = now_ms();
  void *handle = dlopen(dylibPath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
  if (!handle) {
    return @{@"ok" : @NO, @"error" : [NSString stringWithUTF8String:dlerror() ?: "dlopen failed"]};
  }
  // dlopen gives a handle, not a header: find the image by path.
  const struct mach_header_64 *header = NULL;
  char resolved[PATH_MAX];
  const char *real = realpath(dylibPath.fileSystemRepresentation, resolved) ? resolved : dylibPath.fileSystemRepresentation;
  for (uint32_t i = 0; i < _dyld_image_count(); i++) {
    const char *name = _dyld_get_image_name(i);
    if (strcmp(name, dylibPath.fileSystemRepresentation) == 0 || strcmp(name, real) == 0) {
      header = (const struct mach_header_64 *)_dyld_get_image_header(i);
    }
  }
  if (!header) return @{@"ok" : @NO, @"error" : @"loaded image not found"};
  Image image = image_for_header(header);

  NSMutableArray<NSString *> *duplicatedTypes = [NSMutableArray array];
  NSArray<NSString *> *reasons = refusals(image, duplicatedTypes);
  if (reasons.count) {
    return @{@"ok" : @NO, @"refused" : @YES, @"error" : reasons.firstObject, @"reasons" : reasons,
             @"checkMs" : ms(now_ms() - started)};
  }

  __block NSUInteger replacedFunctions = 0, replacedLocal = 0, keptIdentity = 0, added = 0;
  __block PtrMap identity = {0};
  identity.min = UINTPTR_MAX;
  each_symbol(image, ^(const char *name, uintptr_t address, BOOL external, BOOL code) {
    void *original = NULL;
    if (external) {
      original = dlsym(gAppHandle, name + 1);
    } else if (code && is_swift(name) && !is_identity_function(name) && !is_closure(name)) {
      // A private function the app has too: vtables and witness tables may hold it.
      uintptr_t local = (uintptr_t)NSMapGet(gAppLocals, name);
      if (local & 1) original = (void *)(local & ~(uintptr_t)1);
      if (!original) return;
      replacedLocal++;
    } else {
      return;
    }
    if (!original) {
      added++;
      return;
    }
    if (!code || is_identity_function(name)) {
      ptrmap_put(&identity, address, (uintptr_t)original);
      keptIdentity++;
      return;
    }
    NSString *key = @(name);
    NSMutableArray<NSNumber *> *history = gHistory[key];
    if (!history) gHistory[key] = history = [NSMutableArray arrayWithObject:@((uintptr_t)original)];
    for (NSNumber *old in history) ptrmap_put(&gForward, old.unsignedLongValue, address);
    [history addObject:@(address)];
    if (external) replacedFunctions++;
  });
  // The new dylib's own slots for identity symbols point back at the app's.
  NSUInteger identitySlots = 0, slots = 0;
  NSString *failure = rewrite_pointers(image, &identity, YES, &identitySlots);
  ptrmap_clear(&identity);
  // Every image that may still point at old code: the app and each earlier reload.
  [gReloads addObject:[NSValue valueWithBytes:&image objCType:@encode(Image)]];
  if (!failure) failure = rewrite_pointers(gApp, &gForward, NO, &slots);
  for (NSValue *value in gReloads) {
    if (failure) break;
    Image reload;
    [value getValue:&reload size:sizeof(reload)];
    failure = rewrite_pointers(reload, &gForward, YES, &slots);
  }
  if (failure) return @{@"ok" : @NO, @"refused" : @YES, @"error" : [NSString stringWithFormat:@"partly patched: %@", failure]};
  NSUInteger methods = 0;
  typedef struct {
    const void *metadata;
    size_t state;
  } MetadataResponse;
  typedef MetadataResponse (*MetadataAccessor)(size_t request) __attribute__((swiftcall));
  for (Class newClass in objc_classes(image)) {
    Dl_info info;
    if (!dladdr((__bridge void *)newClass, &info) || info.dli_saddr != (__bridge void *)newClass || !info.dli_sname) continue;
    Class appClass = (__bridge Class)dlsym(gAppHandle, info.dli_sname);
    if (!appClass || appClass == newClass) continue;
    // A Swift class the runtime lays out on first use is an unrealized ObjC class until its
    // metadata accessor runs; the reload's own accessor (not the app's) realizes this copy.
    size_t nameLength = strlen(info.dli_sname);
    if (strncmp(info.dli_sname, "$s", 2) == 0 && info.dli_sname[nameLength - 1] == 'N') {
      char accessorName[nameLength + 2];
      memcpy(accessorName, info.dli_sname, nameLength - 1);
      memcpy(accessorName + nameLength - 1, "Ma", 3);
      MetadataAccessor accessor = (MetadataAccessor)dlsym(handle, accessorName);
      if (accessor) accessor(0);
    }
    methods += replace_objc_methods(newClass, appClass);
    methods += replace_objc_methods(object_getClass(newClass), object_getClass(appClass));
  }
  return @{
    @"ok" : @YES,
    @"replacedFunctions" : @(replacedFunctions),
    @"replacedPrivateFunctions" : @(replacedLocal),
    @"keptIdentity" : @(keptIdentity),
    @"identitySlots" : @(identitySlots),
    @"addedSymbols" : @(added),
    @"rewrittenPointers" : @(slots),
    @"objcMethods" : @(methods),
    @"duplicatedTypes" : duplicatedTypes,
    @"patchMs" : ms(now_ms() - started),
  };
}

static void process_request(NSDictionary *request) {
  NSString *file = request[@"file"];
  NSString *name = file.lastPathComponent ?: @"?";
  NSMutableDictionary *event = [@{
    @"event" : @"load",
    @"seq" : request[@"seq"] ?: @0,
    @"file" : file ?: @"",
    @"sourceMtimeMs" : request[@"sourceMtimeMs"] ?: @0,
    @"pid" : @(getpid()),
  } mutableCopy];
  if (request[@"sourceHash"]) event[@"sourceHash"] = request[@"sourceHash"];
  if ([request[@"warmup"] boolValue]) event[@"warmup"] = @YES;
  NSString *error = request[@"error"];
  if (error) {
    // The watcher's compile event is already in the log; only show it.
    NSString *title = [request[@"refused"] boolValue] ? @"refused · rebuild and relaunch" : @"failed · kept last good code";
    show_pill([NSString stringWithFormat:@"%@ %@\n%@", name, title, error], YES);
    return;
  }
  [event addEntriesFromDictionary:load_reload(request[@"dylib"])];
  double refreshStarted = now_ms();
  if ([event[@"ok"] boolValue]) [event addEntriesFromDictionary:refresh_screen()];
  double done = now_ms();
  event[@"refreshMs"] = ms(done - refreshStarted);
  double savedAt = [request[@"savedAtMs"] doubleValue];
  if (savedAt > 0) event[@"saveToScreenMs"] = @(round(done - savedAt));
  event[@"ts"] = @(round(done));
  append_event(event);
  if ([event[@"ok"] boolValue]) {
    show_pill([NSString stringWithFormat:@"Reloaded %@ · %@ ms", name, event[@"saveToScreenMs"] ?: event[@"patchMs"]], NO);
  } else if ([event[@"refused"] boolValue]) {
    show_pill([NSString stringWithFormat:@"%@ refused · rebuild and relaunch\n%@", name, event[@"error"]], YES);
  } else {
    show_pill([NSString stringWithFormat:@"%@ load failed\n%@", name, event[@"error"]], YES);
  }
}

static void drain_inbox(void) {
  NSArray<NSString *> *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:gInbox error:nil];
  NSMutableArray<NSNumber *> *pending = [NSMutableArray array];
  for (NSString *name in names) {
    if (![name.pathExtension isEqualToString:@"json"]) continue;
    NSInteger seq = name.stringByDeletingPathExtension.integerValue;
    if (seq > gLastSeq) [pending addObject:@(seq)];
  }
  [pending sortUsingSelector:@selector(compare:)];
  for (NSNumber *seq in pending) {
    NSString *path = [gInbox stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.json", seq]];
    NSData *data = [NSData dataWithContentsOfFile:path];
    NSDictionary *request = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    gLastSeq = seq.integerValue;
    // A request from another launch's watcher is not for this process.
    if ([request isKindOfClass:NSDictionary.class] && [request[@"nonce"] isEqual:gNonce]) process_request(request);
  }
}

__attribute__((constructor)) static void hot_reload_start(void) {
  NSDictionary<NSString *, NSString *> *env = NSProcessInfo.processInfo.environment;
  gInbox = env[@"OPPI_HOT_RELOAD_INBOX"];
  gEventLog = env[@"OPPI_HOT_RELOAD_EVENTS"];
  gNonce = env[@"OPPI_HOT_RELOAD_NONCE"];
  if (!gInbox || !gNonce) return;
  gReloads = [NSMutableArray array];
  gHistory = [NSMutableDictionary dictionary];
  gForward.min = UINTPTR_MAX;
  find_app_image();
  // Requests written before this launch are history.
  for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:gInbox error:nil]) {
    if ([name.pathExtension isEqualToString:@"json"]) gLastSeq = MAX(gLastSeq, name.stringByDeletingPathExtension.integerValue);
  }
  int fd = open(gInbox.fileSystemRepresentation, O_EVTONLY);
  if (fd < 0) return;
  gInboxSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, (uintptr_t)fd, DISPATCH_VNODE_WRITE, dispatch_get_main_queue());
  dispatch_source_set_event_handler(gInboxSource, ^{ drain_inbox(); });
  dispatch_source_set_cancel_handler(gInboxSource, ^{ close(fd); });
  dispatch_resume(gInboxSource);
  load_app_symbols();
  NSMutableArray<NSString *> *ancestors = [NSMutableArray array];
  for (NSNumber *address in gAppVtableAncestors) [ancestors addObject:demangled(app_descriptor_at(address.unsignedLongValue)->name + 1)];
  [ancestors sortUsingSelector:@selector(compare:)];
  append_event(@{@"event" : @"engine", @"ok" : @YES, @"pid" : @(getpid()), @"image" : @(gApp.path ?: ""),
                 @"nonce" : gNonce, @"vtableAncestors" : ancestors, @"ts" : @(round(now_ms()))});
}
