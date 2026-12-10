// Assertions detect programmer errors: a broken invariant that our own code guarantees.
// They never check data that crossed a trust boundary, such as a request body or a database
// row, because those are operating errors that the Worker validates and answers with a status.
//
// An AssertionError is not an HttpError, so the Worker's request handler answers it with its
// generic 500 "Internal server error" response and logs no state from the failed invariant.

export class AssertionError extends Error {
    constructor(message: string) {
        super(message);
        this.name = 'AssertionError';
    }
}

export function assert(condition: unknown, message: string): asserts condition {
    if (!condition) {
        throw new AssertionError(message);
    }
}
