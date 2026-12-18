#ifndef FASTSCAN_H
#define FASTSCAN_H

#include <stddef.h>
#include <stdint.h>

/// State at the start of a display row: where it begins, which line it belongs
/// to (1-based, local to the scan), and whether it continues a long line.
typedef struct {
    uint64_t offset;
    uint64_t line;
    uint8_t cont;
} fs_checkpoint;

typedef struct {
    fs_checkpoint *checkpoints; /* malloc'd; caller frees with fs_free */
    size_t count;
    uint64_t rows;
    uint64_t lines;
    size_t end; /* offset of the first line not consumed */
} fs_segment;

/// Indexes every line that STARTS in [start, limit). `start` must be a line
/// start. A row ends at '\n' or after `max_row` bytes (backing off so a UTF-8
/// sequence is not split). One checkpoint is recorded per `stride` rows.
/// Returns 0 on success, -1 if memory ran out.
int fs_index_segment(const uint8_t *base, size_t size, size_t start, size_t limit,
                     size_t max_row, size_t stride, fs_segment *out);

void fs_free(void *p);

/// First occurrence of `needle` starting in [from, stop). With `fold`, ASCII
/// letters match either case and `needle` must already be lower-case.
/// Returns SIZE_MAX if there is none.
size_t fs_find(const uint8_t *hay, size_t size, const uint8_t *needle, size_t n,
               size_t from, size_t stop, int fold);

#endif
