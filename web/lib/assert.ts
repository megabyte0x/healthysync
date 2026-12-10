// Assertions detect programmer errors: conditions that our own code guarantees, such as a guide
// having a unique slug or a URL path starting with a slash. They must never check data that
// crossed a trust boundary, such as a route parameter or an environment variable; those are
// operating errors and are handled where they arrive.

/**
 * The error that a failed assertion throws. It has its own name so that a build log or a crash
 * report shows at once that a program invariant broke, not that an input was rejected.
 */
export class AssertionError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "AssertionError";
  }
}

/**
 * Throws an `AssertionError` with `message` unless `condition` is truthy. The return type narrows
 * `condition` for the code that follows, so an assertion also documents the type it guarantees.
 */
export function assert(condition: unknown, message: string): asserts condition {
  if (condition) {
    return;
  }
  throw new AssertionError(message);
}
