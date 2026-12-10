import { assert } from './assert';

// The hosted API must order records exactly as the PostgreSQL source did: ICU "en-US" order,
// with ties between strings that ICU considers equal broken by their UTF-8 bytes.

// The fingerprint corpus covers case, accents, combining marks, punctuation, digits, ligatures,
// astral code points and CJK, so that an ICU change in the runtime shows up in the fingerprint.
const fingerprintCorpus: readonly string[] = [
    '😀', 'a', 'A', 'å', 'ä', 'a b', 'a_b', 'a-b', 'a:b', 'a.b', 'a10', 'a2', 'æ', 'Æ', 'e',
    'é', 'é', 'ss', 'ß', 'z', 'Z', '𐀀', '中文', '日本語',
];

export class SourceCollation {
    readonly collator = new Intl.Collator('en-US', {
        usage: 'sort',
        sensitivity: 'variant',
        numeric: false,
        ignorePunctuation: false,
    });
    private readonly encoder = new TextEncoder();

    compare = (left: string, right: string): number => {
        const order = this.collator.compare(left, right);
        assert(Number.isFinite(order), 'Collator order is a finite number');
        if (order !== 0) {
            return order;
        }
        if (left === right) {
            return 0;
        }
        return this.compareBytes(this.encoder.encode(left), this.encoder.encode(right));
    };

    key = (left: Record<string, any>, right: Record<string, any>): number => {
        // Record rows carry a device and an ID; sync batch rows carry only an export ID.
        if ('id' in left) {
            const deviceOrder = this.compare(left.device_id, right.device_id);
            if (deviceOrder !== 0) {
                return deviceOrder;
            }
            return this.compare(left.id, right.id);
        }
        return this.compare(left.export_id, right.export_id);
    };

    fingerprint() {
        const order = [...fingerprintCorpus].sort(this.compare);
        assert(order.length === fingerprintCorpus.length, 'Sorting keeps every corpus string');
        return { options: this.collator.resolvedOptions(), order };
    }

    // The loop is bounded by the shorter encoding, which the request byte capacity bounds.
    private compareBytes(left: Uint8Array, right: Uint8Array): number {
        const sharedLength = Math.min(left.length, right.length);
        assert(sharedLength <= left.length, 'Shared prefix fits the left bytes');
        assert(sharedLength <= right.length, 'Shared prefix fits the right bytes');
        for (let index = 0; index < sharedLength; index++) {
            if (left[index] !== right[index]) {
                return left[index] - right[index];
            }
        }
        return left.length - right.length;
    }
}
