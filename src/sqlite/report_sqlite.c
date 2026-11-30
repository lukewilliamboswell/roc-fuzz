/*
 * SQLite is built into libhost.a for both platform targets. Keep its options
 * next to the amalgamation so host builds and native report tests agree.
 */
#define SQLITE_THREADSAFE 1
#define SQLITE_OMIT_LOAD_EXTENSION
#define SQLITE_DEFAULT_WAL_SYNCHRONOUS 1
#define SQLITE_ENABLE_MATH_FUNCTIONS
#define SQLITE_PRINTF_PRECISION_LIMIT 100000
#include "sqlite3.c"
