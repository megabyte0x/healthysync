import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';
import { appStoreAPI } from './app-store-api.mjs';
import { appId, buildId, version, releaseNotes } from './prepare-app-store-migration.mjs';

// Submits the prepared migration version for review. Every check of the version, its build,
// review details, release notes and screenshots runs before the first write, and a version that
// is already in review is reported instead of submitted twice. The assertions here check Apple's
// responses: a failed one stops the release, which is the intended handling.

export const versionId = 'eb0e4324-71f2-4266-ad00-55366fd570f2';

const buildNumber = '35';
// App Store Connect returns at most 200 items per page; a longer list stops the release.
const pageItemsMax = '200';
const screenshotsCount = 6;
const statesSubmitted = [
    'WAITING_FOR_REVIEW', 'IN_REVIEW', 'PENDING_APPLE_RELEASE', 'READY_FOR_SALE',
];
const statesSubmittable = ['PREPARE_FOR_SUBMISSION', 'READY_FOR_REVIEW'];
const statesSubmissionClosed = ['COMPLETE', 'CANCELED'];
const reviewFields = [
    'contactFirstName', 'contactLastName', 'contactPhone', 'contactEmail', 'notes',
];
const relation = (type, id) => ({ data: { type, id } });

export async function submitMigration(api) {
    const target = await api(`appStoreVersions/${versionId}`, {
        query: { include: 'app,build,appStoreReviewDetail' },
    });
    const attributes = target.data.attributes;
    submitVerifyVersion(target);
    if (statesSubmitted.includes(attributes.appStoreState)) {
        const state = attributes.appStoreState;
        return { version, build: buildNumber, state, alreadySubmitted: true };
    }
    assert(statesSubmittable.includes(attributes.appStoreState), 'Unexpected version state');
    submitVerifyIncluded(target);
    await submitVerifyLocalizations(api);
    const submission = await submitOpenSubmission(api);
    const itemsPath = `reviewSubmissions/${submission.id}/items`;
    const itemsQuery = { query: { include: 'appStoreVersion', limit: pageItemsMax } };
    let items = await api(itemsPath, itemsQuery);
    assert(!items.links?.next, 'Submission contains other items');
    assert(items.data.length <= 1, 'Submission contains other items');
    if (!items.data.length) {
        await api('reviewSubmissionItems', { method: 'POST', data: {
            type: 'reviewSubmissionItems',
            relationships: {
                reviewSubmission: relation('reviewSubmissions', submission.id),
                appStoreVersion: relation('appStoreVersions', versionId),
            },
        } });
    }
    items = await api(itemsPath, itemsQuery);
    const onlyMigration = 'Submission must contain only the prepared migration';
    assert(!items.links?.next, onlyMigration);
    assert(items.data.length === 1, onlyMigration);
    assert(items.data[0].relationships.appStoreVersion.data.id === versionId, onlyMigration);
    const result = await api(`reviewSubmissions/${submission.id}`, { method: 'PATCH', data: {
        type: 'reviewSubmissions',
        id: submission.id,
        attributes: { submitted: true },
    } });
    return {
        version,
        build: buildNumber,
        versionId,
        submissionId: submission.id,
        state: result.data.attributes.state,
    };
}

function submitVerifyVersion(target) {
    const attributes = target.data.attributes;
    const relationships = target.data.relationships;
    assert.equal(attributes.versionString, version);
    assert.equal(attributes.platform, 'IOS');
    assert.equal(attributes.releaseType, 'AFTER_APPROVAL');
    assert.equal(relationships.app.data.id, appId);
    assert.equal(relationships.build.data.id, buildId);
}

function submitVerifyIncluded(target) {
    const build = target.included.find(x => x.type === 'builds' && x.id === buildId);
    assert.equal(build?.attributes.processingState, 'VALID');
    assert.equal(build.attributes.expired, false);
    const review = target.included.find(x => x.type === 'appStoreReviewDetails')?.attributes;
    assert(review, 'Review information incomplete');
    assert(reviewFields.every(field => review[field]), 'Review information incomplete');
    assert.equal(review.demoAccountRequired, false, 'Unexpected demo account requirement');
}

async function submitVerifyLocalizations(api) {
    const locales = await api(`appStoreVersions/${versionId}/appStoreVersionLocalizations`, {
        query: { limit: pageItemsMax },
    });
    assert(!locales.links?.next, 'Unexpected localization set');
    assert(locales.data.length === 1, 'Unexpected localization set');
    assert(locales.data[0].attributes.locale === 'en-US', 'Unexpected localization set');
    for (const locale of locales.data) {
        assert.equal(locale.attributes.whatsNew, releaseNotes, 'Unexpected release notes');
        assert(locale.attributes.description, 'Store metadata incomplete');
        assert(locale.attributes.supportUrl, 'Store metadata incomplete');
        const sets = await api(`appStoreVersionLocalizations/${locale.id}/appScreenshotSets`, {
            query: { include: 'appScreenshots', limit: pageItemsMax },
        });
        assert(!sets.links?.next, 'Unexpected screenshot set');
        assert(sets.data.length === 1, 'Unexpected screenshot set');
        const displayType = sets.data[0].attributes.screenshotDisplayType;
        assert(displayType === 'APP_IPHONE_65', 'Unexpected screenshot set');
        for (const set of sets.data) {
            submitVerifyScreenshots(set, sets.included ?? []);
        }
    }
}

function submitVerifyScreenshots(set, included) {
    const linked = set.relationships.appScreenshots.data;
    const shots = included.filter(x => {
        return x.type === 'appScreenshots' && linked.some(y => y.id === x.id);
    });
    const delivered = shots.every(x => x.attributes.assetDeliveryState?.state === 'COMPLETE');
    assert(linked.length === screenshotsCount, 'Screenshots not ready');
    assert(new Set(linked.map(x => x.id)).size === screenshotsCount, 'Screenshots not ready');
    assert(shots.length === screenshotsCount, 'Screenshots not ready');
    assert(delivered, 'Screenshots not ready');
}

// Reuses the one open review submission, or creates one when none is open.
async function submitOpenSubmission(api) {
    const submissions = await api(`apps/${appId}/reviewSubmissions`, {
        query: { limit: pageItemsMax },
    });
    assert(!submissions.links?.next, 'Submission list requires pagination');
    const active = submissions.data.filter(x => {
        return !statesSubmissionClosed.includes(x.attributes.state);
    });
    assert(active.length <= 1, 'Other review submissions require inspection');
    const submission = active[0];
    if (submission) {
        assert.equal(submission.attributes.state, 'READY_FOR_REVIEW', 'Another review is active');
        return submission;
    }
    const created = await api('reviewSubmissions', { method: 'POST', data: {
        type: 'reviewSubmissions',
        attributes: { platform: 'IOS' },
        relationships: { app: relation('apps', appId) },
    } });
    return created.data;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
    assert.equal(
        process.env.APP_VERSION,
        version,
        'This submission is only for the verified migration',
    );
    console.log(JSON.stringify(await submitMigration(appStoreAPI()), null, 2));
}
