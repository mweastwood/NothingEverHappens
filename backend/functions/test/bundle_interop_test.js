/**
 * Node.js Bundle Interop Integration Test
 *
 * Verifies that the compiled dart2js bundle (lib/index.js) can be loaded
 * in Node.js and that exported methods and scheduled functions resolve
 * JavaScript Promises correctly without throwing:
 *   NoSuchMethodError: method not found: 'then' (a.then is not a function)
 */

const assert = require('assert');
const path = require('path');

const bundlePath = path.resolve(__dirname, '../lib/index.js');
const funcs = require(bundlePath);

async function runTests() {
  console.log('Running Node.js Bundle Interop Integration Tests...');

  // 1. Verify expected exports
  const expectedExports = [
    'deleteUserAccount',
    'reportExternalTaskEvent',
    'cleanupExpiredHistory',
    'status',
    'scheduleFamilyTasks',
    'processFamilySchedule',
    'requestPartnerHelp',
    'respondPartnerHelp',
    'dayPlan',
    'completeTask',
    'replanDay',
    'oauthServer',
    'mcpServer',
    'processHistoryCleanup',
    'processFamilyScheduleDirect',
    'processExternalTaskEventDirect',
    'queryWhereDirect',
    'getFirebaseAdminDb'
  ];

  for (const name of expectedExports) {
    assert(
      typeof funcs[name] !== 'undefined',
      `Expected export '${name}' was not found in lib/index.js`
    );
  }
  console.log('✔ All expected functions and scheduled handlers exported');

  // Helper to create chained queries
  const batchSets = [];
  const createMockQuery = (docs = []) => {
    const q = {
      doc: (id) => ({
        id: id || 'doc_test',
        get: () => Promise.resolve({
          id: id || 'doc_test',
          exists: false,
          data: () => null,
          ref: { id: id || 'doc_test' }
        }),
        collection: (sub) => createMockQuery([])
      }),
      where: () => createMockQuery(docs),
      limit: (n) => createMockQuery(docs.slice(0, n)),
      get: () => Promise.resolve({
        empty: docs.length === 0,
        size: docs.length,
        docs: docs.map(d => ({
          id: d.id || 'doc_test',
          exists: true,
          ref: {
            id: d.id || 'doc_test',
            collection: (sub) => createMockQuery([])
          },
          data: () => d
        }))
      })
    };
    return q;
  };

  // 2. Test processFamilyScheduleDirect with mock Firestore DB
  const mockTaskDoc = {
    id: 'S-47f3989d-3f6d-4830-aa5f-f3e3eb12e1df',
    title: 'Clean Kitchen',
    description: '',
    familyCompletionMode: 'anyone',
    preferredBy: {},
    isMaster: false,
    futureInstancesCount: 5,
    lastSpawnedDate: { year: 2026, month: 9, day: 12 },
    priority: 'medium',
    schedules: [
      {
        id: 'R-e1da46fa-9236-4141-80ad-eb1119481ff9',
        scheduleId: 'S-47f3989d-3f6d-4830-aa5f-f3e3eb12e1df',
        type: 'weekly',
        interval: 1,
        startDate: { year: 2026, month: 8, day: 16 },
        schedulingPolicy: { type: 'fixedCalendar' },
        missedOccurrencePolicy: { type: 'keepAround', policy: 'preferOlder' },
        dueRelativeTime: { hour: 17, minute: 0, dayOffset: 0 },
        startRelativeTime: { hour: 9, minute: 0, dayOffset: 0 },
        daysOfWeek: [1, 2, 3, 4, 5, 6, 7]
      }
    ],
    assignedUserId: 'z1NuzlWEHVY27tUgXGNFZMaSPlw1',
    activeOccurrenceIndex: 0,
    updatedAt: new Date(),
    skipIfNoCapacity: false,
    estimatedDuration: 15,
    labelIds: ['L-1e2a7255-64af-4ad1-bd93-ee70825fc41c'],
    isFamily: true
  };

  const mockDb = {
    collection: (name) => ({
      doc: (id) => ({
        id: id,
        get: () => Promise.resolve({
          id: id,
          exists: true,
          data: () => ({ name: 'Test Family' }),
          ref: { id: id }
        }),
        collection: (sub) => createMockQuery(sub === 'tasks' ? [mockTaskDoc] : [])
      }),
      where: () => createMockQuery([mockTaskDoc]),
      limit: () => createMockQuery([mockTaskDoc]),
      get: () => createMockQuery([mockTaskDoc]).get()
    }),
    batch: () => ({
      set: (ref, data) => batchSets.push({ ref, data }),
      update: () => {},
      delete: () => {},
      commit: () => Promise.resolve()
    })
  };

  const directResultPromise = funcs.processFamilyScheduleDirect(
    mockDb,
    'fam_test',
    '2026-09-19T00:00:00.000Z'
  );

  assert(
    directResultPromise && typeof directResultPromise.then === 'function',
    'processFamilyScheduleDirect must return a native thenable Promise'
  );

  const directResult = await directResultPromise;
  assert(directResult, 'Result must be returned');
  assert.strictEqual(directResult.familyId, 'fam_test');
  assert.strictEqual(directResult.tasksEvaluated, 1, 'Should evaluate 1 family task');
  assert(directResult.instancesSpawned > 0, 'Should spawn instances for family task');
  assert(!directResult.error, 'Should have no errors during scheduling');
  assert(batchSets.length > 0, 'Should write spawned instances to batch');
  console.log('✔ processFamilyScheduleDirect executes, evaluates isFamily tasks, and spawns instances cleanly');

  // 3. Test processHistoryCleanup with mock Firestore DB
  let historyDocs = [
    { id: 'inst_old_1', status: 'completed', updatedAt: 1715000000000 },
    { id: 'inst_old_2', status: 'skipped', updatedAt: 1715500000000 }
  ];

  const capturedCleanupWhereArgs = [];
  let capturedCleanupCollectionGroup = null;
  const createCleanupQuery = () => {
    const q = {
      where: (field, op, value) => {
        capturedCleanupWhereArgs.push({ field, op, value });
        return q;
      },
      limit: () => ({
        get: () => {
          const current = [...historyDocs];
          historyDocs = [];
          return Promise.resolve({
            empty: current.length === 0,
            size: current.length,
            docs: current.map(d => ({
              id: d.id,
              exists: true,
              ref: { id: d.id },
              data: () => d
            }))
          });
        }
      })
    };
    return q;
  };
  const mockCleanupDb = {
    collectionGroup: (name) => {
      capturedCleanupCollectionGroup = name;
      return createCleanupQuery();
    },
    batch: () => {
      const deleted = [];
      return {
        delete: (ref) => deleted.push(ref),
        commit: () => Promise.resolve()
      };
    }
  };

  const cleanupPromise = funcs.processHistoryCleanup(
    mockCleanupDb,
    1726000000000,
    10,
    5
  );

  assert(
    cleanupPromise && typeof cleanupPromise.then === 'function',
    'processHistoryCleanup must return a native thenable Promise'
  );

  const cleanupResult = await cleanupPromise;
  assert(cleanupResult, 'Cleanup result must be returned');
  assert.strictEqual(cleanupResult.success, true);
  assert.strictEqual(cleanupResult.totalDeleted, 2);
  assert.strictEqual(capturedCleanupCollectionGroup, 'instances');
  assert.strictEqual(capturedCleanupWhereArgs.length, 2);
  assert.strictEqual(capturedCleanupWhereArgs[0].field, 'status');
  assert.strictEqual(capturedCleanupWhereArgs[0].op, 'in');
  assert.strictEqual(capturedCleanupWhereArgs[1].field, 'updatedAt');
  assert.strictEqual(capturedCleanupWhereArgs[1].op, '<=');

  console.log('✔ processHistoryCleanup executes and resolves native Promises cleanly');

  // 4. Test error handling when underlying Firestore query rejects
  const failingDb = {
    collection: () => ({
      doc: () => ({
        id: 'fam_fail',
        get: () => Promise.reject(new Error('Simulated network fault')),
        collection: () => ({
          get: () => Promise.reject(new Error('Simulated network fault'))
        })
      })
    })
  };

  const failingResult = await funcs.processFamilyScheduleDirect(
    failingDb,
    'fam_fail',
    '2026-09-19T00:00:00.000Z'
  );

  assert(
    failingResult && failingResult.error,
    'Expected error to be caught and recorded in summary rather than crashing on a.then'
  );
  assert(
    failingResult.error.includes('Simulated network fault'),
    `Expected simulated failure error message, got: ${failingResult.error}`
  );
  assert(
    !failingResult.error.includes("NoSuchMethodError: method not found: 'then'"),
    `Error should not be NoSuchMethodError: ${failingResult.error}`
  );
  console.log('✔ Error handling caught and recorded rejection without a.then exception');

  // 5. Verify scheduled handler exports
  assert(typeof funcs.scheduleFamilyTasks === 'function', 'scheduleFamilyTasks must be a function');
  assert(typeof funcs.cleanupExpiredHistory === 'function', 'cleanupExpiredHistory must be a function');
  console.log('✔ Scheduled functions are properly configured');

  // 6. Verify subcollection query execution on native JS document references
  const subcollectionDb = {
    collection: () => ({
      doc: () => ({
        id: 'fam_sub',
        get: () => Promise.resolve({
          id: 'fam_sub',
          exists: true,
          data: () => ({ name: 'Sub Test' }),
          ref: {
            id: 'fam_sub',
            collection: () => createMockQuery([mockTaskDoc])
          }
        }),
        collection: () => createMockQuery([mockTaskDoc])
      })
    }),
    batch: () => ({
      set: () => {},
      update: () => {},
      delete: () => {},
      commit: () => Promise.resolve()
    })
  };

  const subResult = await funcs.processFamilyScheduleDirect(
    subcollectionDb,
    'fam_sub',
    '2026-09-19T00:00:00.000Z'
  );
  assert(subResult && subResult.familyId === 'fam_sub', 'Subcollection DB query should succeed without type cast error');
  console.log('✔ Subcollection resolution on native JS document references succeeded cleanly');

  // 7. Verify documents with single field 'o' and numeric string dates in tasks
  const fieldODoc = {
    id: 'S-field-o-test',
    title: 'Field O Task',
    description: '',
    familyCompletionMode: 'anyone',
    preferredBy: {},
    isMaster: false,
    futureInstancesCount: 5,
    lastSpawnedDate: { year: 2026, month: 9, day: 12 },
    priority: 'medium',
    schedules: [
      {
        id: 'R-field-o-rule',
        scheduleId: 'S-field-o-test',
        type: 'weekly',
        interval: 1,
        startDate: { year: 2026, month: 8, day: 16 },
        schedulingPolicy: { type: 'fixedCalendar' },
        missedOccurrencePolicy: { type: 'keepAround', policy: 'preferOlder' },
        dueRelativeTime: { hour: 17, minute: 0, dayOffset: 0 },
        startRelativeTime: { hour: 9, minute: 0, dayOffset: 0 },
        daysOfWeek: [1, 2, 3, 4, 5, 6, 7]
      }
    ],
    updatedAt: '2026',
    o: { nestedData: 'value' },
    isFamily: true
  };

  const fieldODB = {
    collection: () => ({
      doc: () => ({
        id: 'fam_field_o',
        get: () => Promise.resolve({
          id: 'fam_field_o',
          exists: true,
          data: () => ({ name: 'Field O Family', o: { nestedData: 'value' } }),
          ref: {
            id: 'fam_field_o',
            collection: () => createMockQuery([fieldODoc])
          }
        }),
        collection: () => createMockQuery([fieldODoc])
      })
    }),
    batch: () => ({
      set: () => {},
      update: () => {},
      delete: () => {},
      commit: () => Promise.resolve()
    })
  };

  const fieldOResult = await funcs.processFamilyScheduleDirect(
    fieldODB,
    'fam_field_o',
    '2026-09-19T00:00:00.000Z'
  );
  assert(fieldOResult && fieldOResult.familyId === 'fam_field_o', 'Field O DB query should succeed');
  assert.strictEqual(fieldOResult.tasksEvaluated, 1, 'Should evaluate task with field o and year 2026 updatedAt date');
  console.log('✔ Documents with single field o and string ISO dates evaluated cleanly');

  // 8. Verify where query parameter conversion for Map/structured fields (Issue #820)
  const capturedWhereArgs = [];
  const existingInstanceDoc = {
    id: 'inst_existing_123',
    scheduledDate: { year: 2026, month: 9, day: 25 },
    status: 'pending',
    completedByUserIds: []
  };

  const mockTaskEventsDb = {
    collection: (name) => ({
      doc: (id) => ({
        id: id,
        collection: (subName) => ({
          where: (field, op, value) => {
            capturedWhereArgs.push({ field, op, value });
            return {
              where: (f2, op2, v2) => {
                capturedWhereArgs.push({ field: f2, op: op2, value: v2 });
                return {
                  where: (f3, op3, v3) => {
                    capturedWhereArgs.push({ field: f3, op: op3, value: v3 });
                    return {
                      limit: (n) => ({
                        get: () => Promise.resolve({
                          empty: false,
                          size: 1,
                          docs: [{
                            id: existingInstanceDoc.id,
                            exists: true,
                            ref: {
                              id: existingInstanceDoc.id,
                              update: (data) => Promise.resolve()
                            },
                            data: () => existingInstanceDoc
                          }]
                        })
                      })
                    };
                  },
                  limit: (n) => createMockQuery()
                };
              },
              limit: (n) => createMockQuery()
            };
          },
          doc: (id) => ({
            id: id || 'inst_gen_1',
            set: () => Promise.resolve()
          })
        })
      })
    })
  };

  const taskEventPayload = {
    userId: 'user_123',
    providerId: 'petal_count',
    entityType: 'supplement',
    externalId: 'preset_prenatal_morning',
    date: '2026-09-25',
    action: 'completed'
  };

  const eventResult = await funcs.processExternalTaskEventDirect(
    mockTaskEventsDb,
    taskEventPayload,
    '2026-09-25T12:00:00.000Z'
  );

  assert(eventResult && eventResult.success, 'processExternalTaskEventDirect must succeed');
  assert.strictEqual(eventResult.createdNewInstance, false, 'Should update existing instance without creating duplicate');
  assert.strictEqual(eventResult.instanceId, 'inst_existing_123');

  // Verify scheduledDate map conversion in where query clause
  const dateWhereClause = capturedWhereArgs.find(w => w.field === 'scheduledDate');
  assert(dateWhereClause, 'Expected where clause on scheduledDate');
  assert.strictEqual(dateWhereClause.op, '==');
  assert.strictEqual(typeof dateWhereClause.value, 'object', 'Query value must be an object');
  assert.strictEqual(dateWhereClause.value.year, 2026, 'year must match 2026');
  assert.strictEqual(dateWhereClause.value.month, 9, 'month must match 9');
  assert.strictEqual(dateWhereClause.value.day, 25, 'day must match 25');
  assert.strictEqual(Object.prototype.toString.call(dateWhereClause.value), '[object Object]', 'Query value must be a native JavaScript Object');
  assert.strictEqual(Array.isArray(dateWhereClause.value), false, 'Query value must not be an array');
  assert(Object.keys(dateWhereClause.value).includes('year'), 'Object.keys must enumerate properties');
  assert(Object.keys(dateWhereClause.value).includes('month'), 'Object.keys must enumerate properties');
  assert(Object.keys(dateWhereClause.value).includes('day'), 'Object.keys must enumerate properties');
  console.log('✔ JsQuery.where converts Dart Map values to native JavaScript Objects for structured query matching');


  // 9. Verify processExternalTaskEventDirect rejecting cleanly with an error (as rejected Promise)
  let rejectedError = null;
  try {
    await funcs.processExternalTaskEventDirect(
      mockTaskEventsDb,
      { userId: 'user_123' }, // Missing providerId, entityType, externalId, date, action
      '2026-09-25T12:00:00.000Z'
    );
  } catch (err) {
    rejectedError = err;
  }
  assert(rejectedError !== null, 'processExternalTaskEventDirect must reject Promise on invalid payload');
  assert(
    rejectedError.message && rejectedError.message.includes('Missing or invalid required string field'),
    `Expected validation error message but got: ${rejectedError.message}`
  );

  let nullPayloadError = null;
  try {
    await funcs.processExternalTaskEventDirect(mockTaskEventsDb, null);
  } catch (err) {
    nullPayloadError = err;
  }
  assert(nullPayloadError !== null, 'processExternalTaskEventDirect must reject Promise on null payload');
  console.log('✔ processExternalTaskEventDirect cleanly rejects invalid payloads as a rejected Promise');

  // 10. Verify processExternalTaskEventDirect resilient timestamp parsing for now
  for (const nowVal of [
    new Date('2026-09-25T12:00:00.000Z'),
    '1727265600000',
    1727265600000,
    '2026-09-25T12:00:00.000Z'
  ]) {
    const res = await funcs.processExternalTaskEventDirect(
      mockTaskEventsDb,
      taskEventPayload,
      nowVal
    );
    assert(res && res.success, `processExternalTaskEventDirect should succeed with now=${nowVal}`);
  }
  console.log('✔ processExternalTaskEventDirect parses DateTime, Date, numeric string, and epoch now values cleanly');

  // 11. Verify JsQuery.where conversion with DateTime, Iterable/List (in / array-contains-any), and non-String map keys
  const capturedDirectQueries = [];
  const createChainableQuery = () => ({
    where: (f, op, val) => {
      capturedDirectQueries.push({ field: f, op, value: val });
      return createChainableQuery();
    },
    limit: () => createChainableQuery(),
    get: () => Promise.resolve({ empty: true, size: 0, docs: [] })
  });
  const mockQueryDb = {
    collection: () => createChainableQuery()
  };

  await funcs.queryWhereDirect(mockQueryDb, [
    {
      field: 'status',
      op: 'in',
      value: ['pending', 'in_progress', 'completed']
    },
    {
      field: 'tags',
      op: 'array-contains-any',
      value: ['chore', 'home', 'daily']
    },
    {
      field: 'updatedAt',
      op: '<=',
      value: 1727280000000,
      isDateTime: true
    },
    {
      field: 'metadata',
      op: '==',
      isNonStringKeys: true
    }
  ]);

  const inClause = capturedDirectQueries.find(w => w.field === 'status');
  assert(inClause, 'Expected where clause on status');
  assert.strictEqual(inClause.op, 'in');
  assert(Array.isArray(inClause.value), 'Query value for "in" operator must be a native JavaScript Array');
  assert.deepStrictEqual(inClause.value, ['pending', 'in_progress', 'completed']);

  const arrayContainsClause = capturedDirectQueries.find(w => w.field === 'tags');
  assert(arrayContainsClause, 'Expected where clause on tags');
  assert.strictEqual(arrayContainsClause.op, 'array-contains-any');
  assert(Array.isArray(arrayContainsClause.value), 'Query value for "array-contains-any" must be a native JavaScript Array');
  assert.deepStrictEqual(arrayContainsClause.value, ['chore', 'home', 'daily']);

  const dateClause = capturedDirectQueries.find(w => w.field === 'updatedAt');
  assert(dateClause, 'Expected where clause on updatedAt');
  assert.strictEqual(dateClause.op, '<=');
  const isDirectDateOrTimestamp =
    dateClause.value instanceof Date ||
    (typeof dateClause.value.toMillis === 'function' && dateClause.value.toMillis() === 1727280000000) ||
    (typeof dateClause.value.toDate === 'function' && dateClause.value.toDate().getTime() === 1727280000000);
  assert(
    isDirectDateOrTimestamp,
    'Query value for DateTime must be converted to native JavaScript Date or Firestore Timestamp'
  );

  const nonStringKeyClause = capturedDirectQueries.find(w => w.field === 'metadata');
  assert(nonStringKeyClause, 'Expected where clause on metadata');
  assert.strictEqual(typeof nonStringKeyClause.value, 'object');
  assert.strictEqual(nonStringKeyClause.value['1'], 'first');
  assert.strictEqual(nonStringKeyClause.value['2'], 'second');
  console.log('✔ JsQuery.where converts Iterable/List, DateTime, and non-String Map keys cleanly');

  // 12. Verify modular firebase-admin/app, firestore, and auth dependencies
  const admin = require('firebase-admin');
  const appModule = require('firebase-admin/app');
  const firestoreModule = require('firebase-admin/firestore');
  const authModule = require('firebase-admin/auth');

  assert(typeof admin.initializeApp === 'function', 'admin.initializeApp must be a function');
  assert(typeof appModule.initializeApp === 'function', 'firebase-admin/app initializeApp must be a function');
  assert(typeof appModule.getApps === 'function', 'firebase-admin/app getApps must be a function');
  assert(typeof firestoreModule.getFirestore === 'function', 'firebase-admin/firestore getFirestore must be a function');
  assert(typeof firestoreModule.FieldValue === 'function', 'firebase-admin/firestore FieldValue must be available');
  assert(typeof firestoreModule.Timestamp === 'function', 'firebase-admin/firestore Timestamp must be available');
  assert(typeof authModule.getAuth === 'function', 'firebase-admin/auth getAuth must be a function');
  console.log('✔ Modular firebase-admin/app, firebase-admin/firestore, and firebase-admin/auth modules are verified');

  // 13. Verify default modular DB initialization via getFirebaseAdminDb without arguments
  const defaultDb = funcs.getFirebaseAdminDb();
  assert(defaultDb, 'getFirebaseAdminDb() without arguments should return an initialized Firestore instance');
  assert(
    typeof defaultDb.collection === 'function',
    'getFirebaseAdminDb() initialized Firestore instance must have a "collection" method'
  );
  assert(
    typeof defaultDb.batch === 'function',
    'getFirebaseAdminDb() initialized Firestore instance must have a "batch" method'
  );
  const mockDbPassthrough = funcs.getFirebaseAdminDb(mockDb);
  assert.strictEqual(
    mockDbPassthrough,
    mockDb,
    'getFirebaseAdminDb(mockDb) must pass through the provided mock jsDb instance'
  );
  console.log('✔ Default getFirebaseAdminDb() cold start initializes modular Firestore cleanly');

  // 14. Verify modular firebase-admin/messaging and JsMessagingService payload marshaling + stale token pruning
  const messagingModule = require('firebase-admin/messaging');
  assert(
    typeof messagingModule.getMessaging === 'function',
    'firebase-admin/messaging getMessaging must be a function'
  );

  let capturedMulticastPayload = null;
  const mockMessaging = {
    sendEachForMulticast: async (payload) => {
      capturedMulticastPayload = payload;
      return {
        successCount: 1,
        failureCount: 1,
        responses: [
          { success: true, messageId: 'msg-1' },
          {
            success: false,
            error: { code: 'messaging/registration-token-not-registered' },
          },
        ],
      };
    },
  };
  const multicastRes = await funcs.sendMulticastDirect(
    mockMessaging,
    ['tok-live', 'tok-dead'],
    'Help requested: Prep Dinner',
    'Alice asked for help',
    { type: 'partner_help_request', requestId: 'HR-1' },
    null,
    'partner_help_category'
  );
  assert(capturedMulticastPayload, 'Expected multicast payload to be sent');
  assert(Array.isArray(capturedMulticastPayload.tokens), 'tokens must be a native JS Array');
  assert.deepStrictEqual(capturedMulticastPayload.tokens, ['tok-live', 'tok-dead']);
  assert.strictEqual(capturedMulticastPayload.android.priority, 'high');
  assert.strictEqual(
    capturedMulticastPayload.android.notification,
    undefined,
    'Data-only Android push must omit android.notification block'
  );
  assert.strictEqual(
    capturedMulticastPayload.apns.payload.aps.category,
    'partner_help_category',
    'APNs payload must carry partner_help_category for iOS action buttons'
  );
  assert.strictEqual(
    capturedMulticastPayload.apns.payload.aps['content-available'],
    undefined,
    'APNs alert payload must omit content-available to prevent duplicate iOS notifications'
  );
  assert.strictEqual(multicastRes.successCount, 1);
  assert.strictEqual(multicastRes.failureCount, 1);
  assert.deepStrictEqual(multicastRes.invalidTokens, ['tok-dead']);
  console.log('✔ firebase-admin/messaging & JsMessagingService marshal payloads and prune stale tokens cleanly');

  // 15. Verify JsFirestoreDatabase.runTransaction marshaling & Dart return preservation
  const txStore = { 'doc-1': { count: 4 } };
  const mockTxDb = {
    collection: () => ({
      doc: (id) => ({ id }),
    }),
    runTransaction: async (fn) => {
      const tx = {
        get: async (ref) => ({
          id: ref.id,
          exists: Boolean(txStore[ref.id]),
          data: () => txStore[ref.id] || null,
          ref,
        }),
        set: (ref, data) => {
          txStore[ref.id] = data;
        },
      };
      return await fn(tx);
    },
  };
  const txRes = await funcs.runTransactionDirect(mockTxDb, 'doc-1');
  assert.strictEqual(txRes.count, 5);
  assert.strictEqual(txStore['doc-1'].count, 5);
  console.log('✔ JsFirestoreDatabase.runTransaction executes and preserves Dart return values cleanly');

  // 16. Verify JsHttpRequest.query + JsHttpResponse.json across dayPlan, completeTask, and replanDay (apply: true)
  const memDocs = {
    'users/u-alice': { timeZoneOffsetMinutes: 0 },
    'users/u-alice/settings/agile': {
      hoursAvailable: 8.0,
      planningBufferRatio: 0.0,
      timeBlocks: [
        {
          id: 'sleep',
          label: 'Sleep',
          category: 'sleep',
          protection: 'hard',
          startMinute: 1320,
          endMinute: 420,
          enabled: true,
        },
        {
          id: 'work',
          label: 'Work',
          category: 'work',
          protection: 'hard',
          startMinute: 540,
          endMinute: 1020,
          enabled: true,
        },
        {
          id: 'fun',
          label: 'Fun & Recharge',
          category: 'fun',
          protection: 'soft',
          startMinute: 1200,
          endMinute: 1320,
          enabled: true,
        },
      ],
    },
    'users/u-alice/tasks/S-1': {
      id: 'S-1',
      title: 'Deep Clean Kitchen',
      description: '',
      priority: 'medium',
      estimatedDurationMinutes: 90,
      overbookPolicy: 'punt',
      schedules: [
        {
          type: 'oneOff',
          id: 'R-1',
          date: { year: 2026, month: 12, day: 28 },
          startRelativeTime: { dayOffset: 0, hour: 8, minute: 0 },
          dueRelativeTime: { dayOffset: 0, hour: 21, minute: 0 },
        },
      ],
    },
    'users/u-alice/instances/I-1': {
      id: 'I-1',
      scheduleId: 'S-1',
      ruleId: 'R-1',
      title: 'Deep Clean Kitchen',
      description: '',
      scheduledDate: '2026-12-28',
      startRelativeTime: { dayOffset: 0, hour: 8, minute: 0 },
      dueRelativeTime: { dayOffset: 0, hour: 21, minute: 0 },
      priority: 'medium',
      status: 'pending',
      updatedAt: '2026-12-28T09:00:00.000Z',
    },
  };

  const makeMemCollection = (prefix) => {
    const queryObj = (filters = []) => ({
      doc: (id) => {
        const path = `${prefix}/${id}`;
        return {
          id,
          _path: path,
          collection: (sub) => makeMemCollection(`${path}/${sub}`),
          get: async () => ({
            id,
            exists: Object.prototype.hasOwnProperty.call(memDocs, path),
            data: () => memDocs[path] ? { ...memDocs[path] } : null,
            ref: { id, _path: path },
          }),
          set: async (data) => {
            memDocs[path] = { ...data };
          },
        };
      },
      where: (field, op, value) => queryObj([...filters, { field, op, value }]),
      limit: () => queryObj(filters),
      get: async () => {
        const docs = [];
        for (const [k, v] of Object.entries(memDocs)) {
          if (!k.startsWith(`${prefix}/`)) continue;
          const rest = k.slice(prefix.length + 1);
          if (rest.includes('/')) continue;
          const matches = filters.every((f) => f.op === '==' ? v[f.field] === f.value : true);
          if (!matches) continue;
          docs.push({
            id: rest,
            exists: true,
            data: () => ({ ...v }),
            ref: { id: rest, _path: k },
          });
        }
        return { empty: docs.length === 0, size: docs.length, docs };
      },
    });
    return queryObj();
  };

  const mockMemDb = {
    collection: (name) => makeMemCollection(name),
    runTransaction: async (fn) => {
      const pendingWrites = [];
      const tx = {
        get: async (ref) => ({
          id: ref.id,
          exists: Object.prototype.hasOwnProperty.call(memDocs, ref._path),
          data: () => memDocs[ref._path] ? { ...memDocs[ref._path] } : null,
          ref,
        }),
        set: (ref, data) => {
          pendingWrites.push(() => {
            memDocs[ref._path] = { ...data };
          });
        },
      };
      const out = await fn(tx);
      pendingWrites.forEach((w) => w());
      return out;
    },
  };

  const mockAuth = {
    verifyIdToken: async (token) => ({ uid: token }),
  };

  const makeMockRes = () => {
    const capture = { statusCode: 200, body: null };
    const res = {
      status: (code) => {
        capture.statusCode = code;
        return res;
      },
      json: (data) => {
        capture.body = data;
      },
      send: (data) => {
        capture.body = data;
      },
    };
    return { capture, res };
  };

  // 16a. GET /dayPlan with req.query parameters
  const dayPlanRes = makeMockRes();
  await funcs.invokeDayPlanHttpDirect(
    'dayPlan',
    mockMemDb,
    mockAuth,
    {
      method: 'GET',
      headers: { authorization: 'Bearer u-alice' },
      query: { tzOffsetMinutes: '0', date: '2026-12-28', nowMinuteOfDay: '600' },
      body: null,
    },
    dayPlanRes.res,
    '2026-12-28T10:00:00.000Z'
  );
  assert.strictEqual(dayPlanRes.capture.statusCode, 200);
  assert.strictEqual(dayPlanRes.capture.body.success, true);
  assert.strictEqual(dayPlanRes.capture.body.snapshot.day, '2026-12-28');
  assert.strictEqual(dayPlanRes.capture.body.snapshot.activeBlockLabel, 'Work');
  assert.strictEqual(dayPlanRes.capture.body.snapshot.upNext.length, 1);

  // 16b. POST /replanDay with apply: true -> verifies previousSnapshots JSON-encodes DateTime cleanly!
  const replanRes = makeMockRes();
  await funcs.invokeDayPlanHttpDirect(
    'replanDay',
    mockMemDb,
    mockAuth,
    {
      method: 'POST',
      headers: { authorization: 'Bearer u-alice' },
      query: {},
      body: { delayMinutes: 0, apply: true, tzOffsetMinutes: 0 },
    },
    replanRes.res,
    '2026-12-28T19:30:00.000Z'
  );
  assert.strictEqual(
    replanRes.capture.statusCode,
    200,
    `Expected replanDay apply=true HTTP 200, got ${replanRes.capture.statusCode}: ${JSON.stringify(replanRes.capture.body)}`
  );
  assert.strictEqual(replanRes.capture.body.applied, true);
  assert.strictEqual(replanRes.capture.body.appliedCount, 1);
  assert(Array.isArray(replanRes.capture.body.previousSnapshots), 'previousSnapshots must be a JS Array');
  assert.strictEqual(replanRes.capture.body.previousSnapshots.length, 1);
  assert.strictEqual(
    typeof replanRes.capture.body.previousSnapshots[0].updatedAt,
    'string',
    'previousSnapshots.updatedAt must serialize as an ISO-8601 string'
  );

  // 16c. POST /completeTask
  const completeRes = makeMockRes();
  await funcs.invokeDayPlanHttpDirect(
    'completeTask',
    mockMemDb,
    mockAuth,
    {
      method: 'POST',
      headers: { authorization: 'Bearer u-alice' },
      query: {},
      body: { instanceId: 'I-1', tzOffsetMinutes: 0 },
    },
    completeRes.res,
    '2026-12-28T19:35:00.000Z'
  );
  assert.strictEqual(completeRes.capture.statusCode, 200);
  assert.strictEqual(completeRes.capture.body.status, 'completed');
  console.log('✔ dayPlan (with req.query), replanDay (apply=true JSON-safe previousSnapshots), and completeTask verified in compiled JS bundle');

  // 17. Verify full OAuth 2.1 PKCE + persistent refresh + Streamable HTTP MCP round-trip in compiled JS bundle
  const crypto = require('crypto');
  const oauthOrigin = 'https://nothing-ever-happens-prod.web.app';
  const geminiRedirect = 'https://oauth-redirect.googleusercontent.com/r/neh-interop';
  const verifier = 'interop_pkce_verifier_string_that_exceeds_forty_three_chars_001';
  const challenge = crypto
    .createHash('sha256')
    .update(verifier)
    .digest('base64')
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/g, '');

  const makeOAuthRes = () => {
    const capture = { statusCode: 200, headers: {}, body: null, redirectUrl: null };
    const res = {
      status: (code) => { capture.statusCode = code; return res; },
      setHeader: (k, v) => { capture.headers[k.toLowerCase()] = v; return res; },
      json: (data) => { capture.body = data; },
      send: (data) => { capture.body = data; },
      redirect: (code, url) => { capture.statusCode = code; capture.redirectUrl = url; },
    };
    return { capture, res };
  };

  // Enhance mockMemDb with delete + update support for OAuth token rotation & revocation
  const makeFullCollection = (prefix) => {
    const queryObj = (filters = []) => ({
      doc: (id) => {
        const path = `${prefix}/${id}`;
        return {
          id,
          _path: path,
          collection: (sub) => makeFullCollection(`${path}/${sub}`),
          get: async () => ({
            id,
            exists: Object.prototype.hasOwnProperty.call(memDocs, path),
            data: () => memDocs[path] ? { ...memDocs[path] } : null,
            ref: { id, _path: path },
          }),
          set: async (data) => { memDocs[path] = { ...data }; },
          update: async (data) => { memDocs[path] = { ...(memDocs[path] || {}), ...data }; },
          delete: async () => { delete memDocs[path]; },
        };
      },
      where: (field, op, value) => queryObj([...filters, { field, op, value }]),
      limit: () => queryObj(filters),
      get: async () => {
        const docs = [];
        for (const [k, v] of Object.entries(memDocs)) {
          if (!k.startsWith(`${prefix}/`)) continue;
          const rest = k.slice(prefix.length + 1);
          if (rest.includes('/')) continue;
          const matches = filters.every((f) => f.op === '==' ? v[f.field] === f.value : true);
          if (!matches) continue;
          docs.push({
            id: rest,
            exists: true,
            data: () => ({ ...v }),
            ref: { id: rest, _path: k },
          });
        }
        return { empty: docs.length === 0, size: docs.length, docs };
      },
    });
    return queryObj();
  };
  const oauthMemDb = {
    collection: (name) => makeFullCollection(name),
    runTransaction: async (fn) => {
      const writes = [];
      const tx = {
        get: async (ref) => ({
          id: ref.id,
          exists: Object.prototype.hasOwnProperty.call(memDocs, ref._path),
          data: () => memDocs[ref._path] ? { ...memDocs[ref._path] } : null,
          ref,
        }),
        set: (ref, data) => { writes.push(() => { memDocs[ref._path] = { ...data }; }); },
        update: (ref, data) => { writes.push(() => { memDocs[ref._path] = { ...(memDocs[ref._path] || {}), ...data }; }); },
        delete: (ref) => { writes.push(() => { delete memDocs[ref._path]; }); },
      };
      const out = await fn(tx);
      writes.forEach((w) => w());
      return out;
    },
  };

  // 17a. Dynamic Client Registration
  const dcrRes = makeOAuthRes();
  await funcs.invokeOAuthHttpDirect(
    oauthMemDb,
    mockAuth,
    {
      method: 'POST',
      path: '/oauth/register',
      headers: {},
      query: {},
      body: { client_name: 'Gemini Interop', redirect_uris: [geminiRedirect] },
    },
    dcrRes.res,
    oauthOrigin,
    '2026-12-28T19:30:00.000Z'
  );
  assert.strictEqual(dcrRes.capture.statusCode, 201);
  const regClientId = dcrRes.capture.body.client_id;

  // 17b-1. GET /oauth/authorize -> 302 /oauth/consent?request_id=...
  const authzRes = makeOAuthRes();
  await funcs.invokeOAuthHttpDirect(
    oauthMemDb,
    mockAuth,
    {
      method: 'GET',
      path: '/oauth/authorize',
      headers: {},
      query: {
        response_type: 'code',
        client_id: regClientId,
        redirect_uri: geminiRedirect,
        code_challenge: challenge,
        code_challenge_method: 'S256',
        scope: 'mcp:read mcp:write',
        state: 's1',
      },
      body: null,
    },
    authzRes.res,
    oauthOrigin,
    '2026-12-28T19:30:00.000Z'
  );
  assert.strictEqual(authzRes.capture.statusCode, 302);
  const consentUrl = new URL(authzRes.capture.redirectUrl);
  assert.strictEqual(consentUrl.pathname, '/oauth/consent');
  const requestId = consentUrl.searchParams.get('request_id');
  assert(requestId && requestId.startsWith('neh_req_'), 'Expected server-issued request_id');
  assert.strictEqual(consentUrl.searchParams.get('client_name'), null, 'Must not leak spoofable client_name in consent URL');

  // 17b-2. GET /oauth/authorize/request?request_id=... returns authoritative metadata
  const lookupRes = makeOAuthRes();
  await funcs.invokeOAuthHttpDirect(
    oauthMemDb,
    mockAuth,
    {
      method: 'GET',
      path: '/oauth/authorize/request',
      headers: {},
      query: { request_id: requestId },
      body: null,
    },
    lookupRes.res,
    oauthOrigin,
    '2026-12-28T19:30:00.000Z'
  );
  assert.strictEqual(lookupRes.capture.statusCode, 200);
  assert.strictEqual(lookupRes.capture.body.client_name, 'Gemini Interop');

  // 17b-3. Approve consent using request_id -> mint auth code
  const approveRes = makeOAuthRes();
  await funcs.invokeOAuthHttpDirect(
    oauthMemDb,
    mockAuth,
    {
      method: 'POST',
      path: '/oauth/approve',
      headers: { authorization: 'Bearer u-alice' },
      query: {},
      body: {
        request_id: requestId,
        approved: true,
      },
    },
    approveRes.res,
    oauthOrigin,
    '2026-12-28T19:30:00.000Z'
  );
  assert.strictEqual(approveRes.capture.statusCode, 200);
  const authCode = new URL(approveRes.capture.body.redirectUrl).searchParams.get('code');
  assert(authCode && authCode.startsWith('neh_code_'), 'Expected minted auth code');

  // 17c. Exchange code with PKCE verifier
  const tokRes = makeOAuthRes();
  await funcs.invokeOAuthHttpDirect(
    oauthMemDb,
    mockAuth,
    {
      method: 'POST',
      path: '/oauth/token',
      headers: {},
      query: {},
      body: `grant_type=authorization_code&code=${authCode}&redirect_uri=${encodeURIComponent(geminiRedirect)}&client_id=${regClientId}&code_verifier=${verifier}`,
    },
    tokRes.res,
    oauthOrigin,
    '2026-12-28T19:30:00.000Z'
  );
  assert.strictEqual(tokRes.capture.statusCode, 200);
  const accessTok = tokRes.capture.body.access_token;
  const refreshTok = tokRes.capture.body.refresh_token;
  assert(accessTok.startsWith('neh_at_'));
  assert(refreshTok.startsWith('neh_rt_'));

  // 17d. Call MCP initialize + get_day_plan using OAuth 2.1 access token
  const mcpInit = makeOAuthRes();
  await funcs.invokeMcpHttpDirect(
    oauthMemDb,
    mockAuth,
    null,
    {
      method: 'POST',
      path: '/mcp',
      headers: { authorization: `Bearer ${accessTok}` },
      query: {},
      body: { jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2025-06-18' } },
    },
    mcpInit.res,
    oauthOrigin,
    '2026-12-28T19:31:00.000Z'
  );
  assert.strictEqual(mcpInit.capture.statusCode, 200);
  assert.strictEqual(mcpInit.capture.body.result.serverInfo.name, 'nothing-ever-happens');

  // 17e. Persistent refresh token stays identical across refresh
  const refRes = makeOAuthRes();
  await funcs.invokeOAuthHttpDirect(
    oauthMemDb,
    mockAuth,
    {
      method: 'POST',
      path: '/oauth/token',
      headers: {},
      query: {},
      body: { grant_type: 'refresh_token', refresh_token: refreshTok, client_id: regClientId },
    },
    refRes.res,
    oauthOrigin,
    '2026-12-28T20:15:00.000Z'
  );
  assert.strictEqual(refRes.capture.statusCode, 200);
  assert.strictEqual(refRes.capture.body.refresh_token, refreshTok);
  console.log('✔ OAuth 2.1 PKCE + DCR + persistent refresh + Streamable HTTP MCP verified in compiled JS bundle');

  console.log('\nAll Node.js Bundle Interop Integration Tests passed successfully!');
}

runTests().catch((err) => {
  console.error('\n❌ Node.js Bundle Interop Integration Tests FAILED:', err);
  process.exit(1);
});
