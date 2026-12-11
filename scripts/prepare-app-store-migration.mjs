import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';
import { appStoreAPI, appId } from './app-store-api.mjs';

// Prepares the App Store draft for the verified 1.0.3 migration build. Every check runs before
// the first write, and every write is idempotent, so a failed run can simply be repeated. The
// assertions here check Apple's responses: a failed one stops the release, which is the intended
// handling of an unexpected App Store state.

export { appId };
export const buildId = '8db9cee3-41ae-40b3-a512-e52c2ecd7751';
export const version = '1.0.3';
export const releaseNotes = 'Improved hosted syncing reliability.\n' +
    'Existing data, access tokens and Health permissions are preserved.\n' +
    'For external agents using the legacy URL, update only the endpoint. ' +
    'See https://healthysync.app/docs/agent-access#cloudflare-migration.';

const buildNumber = '35';
const baselineVersion = '1.0.2';
// App Store Connect returns at most 200 items per page; a longer list stops the release.
const pageItemsMax = '200';
const relation = (type, id) => ({ data: { type, id } });

export async function prepareMigration(api) {
    await prepareVerifyApp(api);
    await prepareVerifyBuild(api);
    const { versions, prior } = await prepareBaseline(api);
    const target = await prepareDraft(api, versions, prior);
    assert.equal(
        target.attributes.appStoreState,
        'PREPARE_FOR_SUBMISSION',
        'Target is not an editable draft',
    );
    assert.equal(
        target.attributes.releaseType,
        prior.attributes.releaseType,
        'Draft has a different release policy',
    );
    const details = (await api(`appStoreVersions/${target.id}`, {
        query: { include: 'build' },
    })).data;
    const selectedBuild = details.relationships.build.data?.id;
    assert(!selectedBuild || selectedBuild === buildId, 'Draft has another build selected');
    const localizations = await prepareLocalizations(api, target);
    for (const locale of localizations.data) {
        await api(`appStoreVersionLocalizations/${locale.id}`, { method: 'PATCH', data: {
            type: 'appStoreVersionLocalizations',
            id: locale.id,
            attributes: { whatsNew: releaseNotes },
        } });
    }
    if (!selectedBuild) {
        await api(`appStoreVersions/${target.id}`, { method: 'PATCH', data: {
            type: 'appStoreVersions',
            id: target.id,
            relationships: { build: relation('builds', buildId) },
        } });
    }
    return {
        version,
        build: buildNumber,
        versionId: target.id,
        releaseType: target.attributes.releaseType,
        localizations: localizations.data.map(x => x.attributes.locale),
        state: target.attributes.appStoreState,
    };
}

async function prepareVerifyApp(api) {
    const app = (await api(`apps/${appId}`)).data;
    assert.equal(app.attributes.bundleId, 'com.megabyte0x.HealthSync', 'Unexpected app');
}

async function prepareVerifyBuild(api) {
    const build = await api(`builds/${buildId}`, { query: { include: 'app,preReleaseVersion' } });
    assert.equal(build.data.relationships.app.data.id, appId, 'Wrong build owner');
    assert.equal(build.data.attributes.version, buildNumber, 'Unexpected build');
    assert.equal(build.data.attributes.processingState, 'VALID', 'Build not processed');
    assert.equal(build.data.attributes.expired, false, 'Build expired');
    const prereleaseId = build.data.relationships.preReleaseVersion.data.id;
    const prerelease = build.included.find(x => {
        return x.type === 'preReleaseVersions' && x.id === prereleaseId;
    });
    assert.equal(prerelease?.attributes.version, version, 'Unexpected app version');
    assert.equal(prerelease?.attributes.platform, 'IOS', 'Unexpected platform');
}

async function prepareBaseline(api) {
    const versions = await api(`apps/${appId}/appStoreVersions`, {
        query: { limit: pageItemsMax, 'filter[platform]': 'IOS' },
    });
    assert(!versions.links?.next, 'Version list requires pagination');
    const prior = versions.data.find(x => x.attributes.versionString === baselineVersion);
    assert.equal(prior?.attributes.appStoreState, 'READY_FOR_SALE', 'Expected released baseline');
    assert.equal(prior.attributes.releaseType, 'AFTER_APPROVAL', 'Unexpected release policy');
    return { versions, prior };
}

// Reuses the draft from an earlier run, or creates it with the baseline's release policy.
async function prepareDraft(api, versions, prior) {
    const existing = versions.data.find(x => x.attributes.versionString === version);
    if (existing) {
        return existing;
    }
    const created = await api('appStoreVersions', { method: 'POST', data: {
        type: 'appStoreVersions',
        attributes: {
            platform: 'IOS',
            versionString: version,
            copyright: prior.attributes.copyright,
            releaseType: prior.attributes.releaseType,
        },
        relationships: { app: relation('apps', appId) },
    } });
    return created.data;
}

// Release notes are English only, so a translated localization stops the release.
async function prepareLocalizations(api, target) {
    const localizations = await api(`appStoreVersions/${target.id}/appStoreVersionLocalizations`, {
        query: { limit: pageItemsMax },
    });
    assert(!localizations.links?.next, 'Expected inherited localizations');
    assert(localizations.data.length > 0, 'Expected inherited localizations');
    const english = localizations.data.every(x => /^en(-|$)/.test(x.attributes.locale));
    assert(english, 'Release notes need additional translations');
    return localizations;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
    assert.equal(
        process.env.APP_VERSION,
        version,
        'This preparation is only for the verified 1.0.3 candidate',
    );
    console.log(JSON.stringify(await prepareMigration(appStoreAPI()), null, 2));
}
