#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum {
  kMaxRecords = 8192,
  kMaxBatch = 1024,
  kMaxIdBytes = 255,
  kSlotCount = 2 * kMaxRecords,
};

_Static_assert((kSlotCount & (kSlotCount - 1)) == 0,
               "hash table size must be a power of two");

typedef struct {
  uint32_t hash;
  unsigned position;
  unsigned length;
  unsigned char id[kMaxIdBytes];
} Entry;

static Entry entries[kMaxRecords];
static unsigned slots[kSlotCount];
static unsigned char scratch[kMaxBatch * (1 + kMaxIdBytes)];
static unsigned raw_count;
static unsigned distinct_count;
static bool borrowed;

__attribute__((export_name("og_alloc"))) unsigned char* replay_alloc(
    unsigned bytes) {
  if (borrowed || bytes > sizeof(scratch)) __builtin_trap();
  borrowed = true;
  return scratch;
}

__attribute__((export_name("og_free"))) void replay_free(unsigned char* ptr,
                                                         unsigned bytes) {
  if (!borrowed || ptr != scratch || bytes > sizeof(scratch)) __builtin_trap();
  borrowed = false;
}

__attribute__((export_name("replay_reset"))) void replay_reset(void) {
  if (borrowed) __builtin_trap();
  for (unsigned i = 0; i < kSlotCount; ++i) slots[i] = 0;
  raw_count = 0;
  distinct_count = 0;
}

static uint32_t id_hash(const unsigned char* id, unsigned length) {
  uint32_t hash = UINT32_C(2166136261);
  for (unsigned i = 0; i < length; ++i) {
    hash = (hash ^ id[i]) * UINT32_C(16777619);
  }
  return hash;
}

static bool same_id(const Entry* entry, const unsigned char* id,
                    unsigned length, uint32_t hash) {
  if (entry->hash != hash || entry->length != length) return false;
  for (unsigned i = 0; i < length; ++i) {
    if (entry->id[i] != id[i]) return false;
  }
  return true;
}

static void record_id(const unsigned char* id, unsigned length) {
  const uint32_t hash = id_hash(id, length);
  unsigned slot = hash & (kSlotCount - 1);
  while (slots[slot]) {
    Entry* entry = &entries[slots[slot] - 1];
    if (same_id(entry, id, length, hash)) {
      entry->position = raw_count;
      return;
    }
    slot = (slot + 1) & (kSlotCount - 1);
  }
  Entry* entry = &entries[distinct_count++];
  entry->hash = hash;
  entry->length = length;
  entry->position = raw_count;
  for (unsigned i = 0; i < length; ++i) entry->id[i] = id[i];
  slots[slot] = distinct_count;
}

__attribute__((export_name("replay_batch"))) void replay_batch(
    const unsigned char* data, unsigned bytes, unsigned base) {
  if (!borrowed || data != scratch || bytes > sizeof(scratch) ||
      base != raw_count) {
    __builtin_trap();
  }
  unsigned count = 0;
  while (bytes) {
    const unsigned length = *data++;
    --bytes;
    if (length > bytes || count == kMaxBatch || raw_count == kMaxRecords) {
      __builtin_trap();
    }
    record_id(data, length);
    data += length;
    bytes -= length;
    ++raw_count;
    ++count;
  }
}

__attribute__((export_name("replay_finish"))) unsigned replay_finish(
    unsigned expected) {
  if (raw_count != expected) __builtin_trap();
  return distinct_count;
}

/* The assembly page export calls this for each of its 16 result slots. */
int replay_position(unsigned ordinal) {
  return ordinal < distinct_count ? (int)entries[ordinal].position : -1;
}
