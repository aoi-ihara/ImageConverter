#include <avif/avif.h>
static inline int validMap(const avifGainMap *g) {
 if (!g || !g->image || !g->baseHdrHeadroom.d || !g->alternateHdrHeadroom.d ||
     (uint64_t)g->baseHdrHeadroom.n * g->alternateHdrHeadroom.d ==
       (uint64_t)g->alternateHdrHeadroom.n * g->baseHdrHeadroom.d) return 0;
 for(int c=0;c<3;c++){
   if(!g->gainMapGamma[c].n || !g->gainMapGamma[c].d ||
      !g->baseOffset[c].d || !g->alternateOffset[c].d ||
      !g->gainMapMin[c].d || !g->gainMapMax[c].d ||
      (double)g->gainMapMin[c].n/g->gainMapMin[c].d >
      (double)g->gainMapMax[c].n/g->gainMapMax[c].d) return 0;
 }
 return 1;
}

static inline int sameGainMetadata(const avifGainMap *a, const avifGainMap *b) {
#define SAME(field) (a->field.n == b->field.n && a->field.d == b->field.d)
    if (!SAME(baseHdrHeadroom) || !SAME(alternateHdrHeadroom) ||
        a->useBaseColorSpace != b->useBaseColorSpace) return 0;
    for (int c = 0; c < 3; ++c) {
        if (!SAME(gainMapMin[c]) || !SAME(gainMapMax[c]) || !SAME(gainMapGamma[c]) ||
            !SAME(baseOffset[c]) || !SAME(alternateOffset[c])) return 0;
    }
#undef SAME
    return 1;
}
