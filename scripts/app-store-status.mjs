import { appStoreAPI, appId } from './app-store-api.mjs';

// Prints the App Store state that the release workflow needs before it prepares or submits a
// version: recent versions and builds, and how complete the migration draft is. It only reads.

// App Store Connect returns at most 200 items per page; the status report reads one page.
const pageItemsMax = '200';
const versionsShownMax = '10';
const buildsShownMax = '5';
const migrationVersion = '1.0.3';
const reviewContactFields = ['contactFirstName', 'contactLastName', 'contactPhone', 'contactEmail'];

const request = appStoreAPI();
const get = (path, query) => request(path, { query });

const versions = await request(`apps/${appId}/appStoreVersions`, { query: {
    limit: versionsShownMax,
    'fields[appStoreVersions]': 'versionString,appStoreState,releaseType',
} });
const builds = await request('builds', { query: {
    'filter[app]': appId,
    sort: '-uploadedDate',
    limit: buildsShownMax,
    'fields[builds]': 'version,processingState,uploadedDate,expired,preReleaseVersion',
    include: 'preReleaseVersion',
    'fields[preReleaseVersions]': 'version,platform',
} });
const draft = versions.data.find(x => x.attributes.versionString === migrationVersion);
let migrationDraft;
if (draft) {
    migrationDraft = await draftStatus(draft);
}
console.log(JSON.stringify({
    versions: versions.data.map(({ id, attributes }) => ({ id, ...attributes })),
    builds: builds.data.map(({ id, attributes, relationships }) => ({
        id,
        ...attributes,
        appVersion: builds.included
            ?.find(item => item.id === relationships.preReleaseVersion?.data?.id)
            ?.attributes.version,
    })),
    migrationDraft,
}, null, 2));

async function draftStatus(draft) {
    const details = await get(`appStoreVersions/${draft.id}`, {
        include: 'build,appStoreReviewDetail',
    });
    const review = details.included?.find(x => x.type === 'appStoreReviewDetails')?.attributes;
    const locales = await get(`appStoreVersions/${draft.id}/appStoreVersionLocalizations`, {
        limit: pageItemsMax,
    });
    const localizedMetadata = [];
    for (const locale of locales.data) {
        localizedMetadata.push(await localeStatus(locale));
    }
    const contactComplete = reviewContactFields.every(field => review?.[field]);
    return {
        versionId: draft.id,
        selectedBuildId: details.data.relationships.build.data?.id,
        reviewContactComplete: Boolean(review && contactComplete),
        reviewNotesPresent: Boolean(review?.notes),
        demoAccountRequired: review?.demoAccountRequired,
        localizations: localizedMetadata,
    };
}

async function localeStatus(locale) {
    const sets = await get(`appStoreVersionLocalizations/${locale.id}/appScreenshotSets`, {
        include: 'appScreenshots',
        limit: pageItemsMax,
    });
    return {
        locale: locale.attributes.locale,
        hasDescription: Boolean(locale.attributes.description),
        hasSupportURL: Boolean(locale.attributes.supportUrl),
        whatsNew: locale.attributes.whatsNew,
        screenshotSets: sets.data.map(set => screenshotSetStatus(set, sets.included ?? [])),
    };
}

function screenshotSetStatus(set, included) {
    const linked = set.relationships.appScreenshots.data;
    const shots = included.filter(x => {
        return x.type === 'appScreenshots' && linked.some(y => y.id === x.id);
    });
    const delivered = shots.every(x => x.attributes.assetDeliveryState?.state === 'COMPLETE');
    return {
        displayType: set.attributes.screenshotDisplayType,
        count: shots.length,
        allComplete: shots.length > 0 && delivered,
    };
}
