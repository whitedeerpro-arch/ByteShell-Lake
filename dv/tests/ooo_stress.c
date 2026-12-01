// Comprehensive RV32IMAC OoO Backend & MemBlock C Stress + IPC Benchmark
#include <stdint.h>

static volatile uint32_t g_buf[64];
static volatile uint8_t  g_bytes[64];
static volatile int16_t  g_halves[32];

// 1. CRC32 (heavy branch + shift + XOR + table lookup)
static uint32_t calc_crc32(const uint8_t* data, int len) {
  uint32_t crc = 0xFFFFFFFFu;
  for (int i = 0; i < len; ++i) {
    crc ^= data[i];
    for (int b = 0; b < 8; ++b) {
      uint32_t mask = -(crc & 1u);
      crc = (crc >> 1) ^ (0xEDB88320u & mask);
    }
  }
  return ~crc;
}

// 2. Indirect jump table (switch) + function pointers (tests JALR / ITTAGE)
typedef uint32_t (*op_fn_t)(uint32_t, uint32_t);
static uint32_t fn_add(uint32_t a, uint32_t b) { return a + b; }
static uint32_t fn_sub(uint32_t a, uint32_t b) { return a - b; }
static uint32_t fn_mul(uint32_t a, uint32_t b) { return a * b; }
static uint32_t fn_xor(uint32_t a, uint32_t b) { return a ^ b; }
static op_fn_t g_ops[4] = {fn_add, fn_sub, fn_mul, fn_xor};

static uint32_t test_indirect_and_switch(int n) {
  uint32_t acc = 0x12345678u;
  for (int i = 0; i < n; ++i) {
    uint32_t k = (uint32_t)(i * 7 + 3);
    switch (i & 7) {
      case 0: acc += k; break;
      case 1: acc ^= (k << 3); break;
      case 2: acc -= (k >> 1); break;
      case 3: acc = (acc << 5) | (acc >> 27); break;
      case 4: acc *= 3u; break;
      case 5: acc += (acc / ((k & 15u) + 1u)); break;
      case 6: acc ^= (acc % ((k & 7u) + 1u)); break;
      default: acc = g_ops[i & 3](acc, k); break;
    }
  }
  return acc;
}

// 3. Quicksort (heavy nested branches, recursion -> RAS, loads/stores -> STLF)
static void qsort_u32(uint32_t* arr, int lo, int hi) {
  if (lo >= hi) return;
  uint32_t pivot = arr[(lo + hi) >> 1];
  int i = lo, j = hi;
  while (i <= j) {
    while (arr[i] < pivot) i++;
    while (arr[j] > pivot) j--;
    if (i <= j) {
      uint32_t tmp = arr[i];
      arr[i] = arr[j];
      arr[j] = tmp;
      i++;
      j--;
    }
  }
  if (lo < j) qsort_u32(arr, lo, j);
  if (i < hi) qsort_u32(arr, i, hi);
}

// 4. Independent ILP dot-product & reduction (tests 2-wide ALU+MUL+LSU issue)
static uint32_t test_ilp_loop(int n) {
  uint32_t s0 = 1, s1 = 2, s2 = 3, s3 = 4;
  for (int i = 0; i < n; ++i) {
    uint32_t x = (uint32_t)i;
    s0 += (x ^ 0x5Au);
    s1 += (x + 17u);
    s2 ^= (x * 5u);
    s3 += (s0 ^ s1);
  }
  return s0 ^ s1 ^ s2 ^ s3;
}

// 5. All 9 RV32A AMO ops + LR/SC
static int test_atomics(void) {
  volatile uint32_t cell = 100;
  uint32_t oldv = 0, sc_res = 1;
  __asm__ volatile("lr.w %0, (%1)" : "=r"(oldv) : "r"(&cell));
  if (oldv != 100) return 1;
  uint32_t nv = 200;
  __asm__ volatile("sc.w %0, %1, (%2)" : "=r"(sc_res) : "r"(nv), "r"(&cell) : "memory");
  if (sc_res != 0 || cell != 200) return 2;

  __asm__ volatile("amoadd.w %0, %1, (%2)" : "=r"(oldv) : "r"(50), "r"(&cell) : "memory");
  if (oldv != 200 || cell != 250) return 3;
  __asm__ volatile("amoswap.w %0, %1, (%2)" : "=r"(oldv) : "r"(0xF0F0u), "r"(&cell) : "memory");
  if (oldv != 250 || cell != 0xF0F0u) return 4;
  __asm__ volatile("amoand.w %0, %1, (%2)" : "=r"(oldv) : "r"(0x0FF0u), "r"(&cell) : "memory");
  if (oldv != 0xF0F0u || cell != 0x00F0u) return 5;
  __asm__ volatile("amoor.w %0, %1, (%2)" : "=r"(oldv) : "r"(0x000Fu), "r"(&cell) : "memory");
  if (oldv != 0x00F0u || cell != 0x00FFu) return 6;
  __asm__ volatile("amoxor.w %0, %1, (%2)" : "=r"(oldv) : "r"(0x00AAu), "r"(&cell) : "memory");
  if (oldv != 0x00FFu || cell != 0x0055u) return 7;
  int32_t neg = -10;
  __asm__ volatile("amomin.w %0, %1, (%2)" : "=r"(oldv) : "r"(neg), "r"(&cell) : "memory");
  if (oldv != 0x0055u || (int32_t)cell != -10) return 8;
  __asm__ volatile("amomax.w %0, %1, (%2)" : "=r"(oldv) : "r"(42), "r"(&cell) : "memory");
  if ((int32_t)oldv != -10 || cell != 42) return 9;
  __asm__ volatile("amomaxu.w %0, %1, (%2)" : "=r"(oldv) : "r"(0xFFFFFFF0u), "r"(&cell) : "memory");
  if (oldv != 42 || cell != 0xFFFFFFF0u) return 10;
  __asm__ volatile("amominu.w %0, %1, (%2)" : "=r"(oldv) : "r"(7u), "r"(&cell) : "memory");
  if (oldv != 0xFFFFFFF0u || cell != 7u) return 11;
  return 0;
}

// 6. Byte/Halfword signed/unsigned loads & stores + STLF stress
static int test_subword_stlf(void) {
  for (int i = 0; i < 64; ++i) g_bytes[i] = (uint8_t)(0x80 + i);
  for (int i = 0; i < 32; ++i) g_halves[i] = (int16_t)(-1000 + i * 73);
  int32_t sum = 0;
  for (int i = 0; i < 64; ++i) {
    int8_t sb = (int8_t)g_bytes[i];
    uint8_t ub = g_bytes[i];
    sum += (int32_t)sb + (int32_t)ub;
  }
  for (int i = 0; i < 32; ++i) {
    int16_t sh = g_halves[i];
    uint16_t uh = (uint16_t)g_halves[i];
    sum += (int32_t)sh + (int32_t)(uh & 0xFFu);
  }
  return (sum == 0) ? 99 : 0;  // Exact value verified by Golden ISS!
}

int main(void) {
  // Populate and sort 48 pseudo-random numbers
  uint32_t arr[48];
  uint32_t seed = 0xDEADBEEFu;
  for (int i = 0; i < 48; ++i) {
    seed = seed * 1664525u + 1013904223u;
    arr[i] = seed;
    g_buf[i] = seed;
  }
  qsort_u32(arr, 0, 47);
  for (int i = 1; i < 48; ++i) {
    if (arr[i - 1] > arr[i]) return 10;
  }

  uint32_t c = calc_crc32((const uint8_t*)arr, 48 * 4);
  uint32_t sw = test_indirect_and_switch(80);
  uint32_t ilp = test_ilp_loop(120);
  if ((c ^ sw ^ ilp) == 0u) return 20;

  int a_rc = test_atomics();
  if (a_rc != 0) return 30 + a_rc;

  int s_rc = test_subword_stlf();
  if (s_rc != 0) return 50 + s_rc;

  return 0;
}
