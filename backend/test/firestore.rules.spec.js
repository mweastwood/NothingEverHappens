const { assertSucceeds, assertFails, initializeTestEnvironment } = require('@firebase/rules-unit-testing');
const fs = require('fs');
const path = require('path');

describe('Firestore Security Rules', () => {
  let testEnv;

  before(async () => {
    testEnv = await initializeTestEnvironment({
      projectId: 'demo-nothing-ever-happens-test',
      firestore: {
        rules: fs.readFileSync(path.resolve(__dirname, '../db/firestore.rules'), 'utf8'),
        host: '127.0.0.1',
        port: 8080,
      },
    });
  });

  after(async () => {
    await testEnv.cleanup();
  });

  beforeEach(async () => {
    await testEnv.clearFirestore();
  });

  // Helper to run operations with rules disabled (to seed data)
  async function seedData(callback) {
    await testEnv.withSecurityRulesDisabled(callback);
  }

  describe('Users collection', () => {
    it('allows a user to read and write their own profile', async () => {
      const aliceContext = testEnv.authenticatedContext('alice');
      const db = aliceContext.firestore();

      await assertSucceeds(db.collection('users').doc('alice').set({
        displayName: 'Alice',
        email: 'alice@example.com'
      }));

      await assertSucceeds(db.collection('users').doc('alice').get());
    });

    it('denies a user from writing to another user\'s profile if not in same family or not a parent', async () => {
      const aliceContext = testEnv.authenticatedContext('alice');
      const db = aliceContext.firestore();

      await assertFails(db.collection('users').doc('bob').set({
        displayName: 'Bob Clone'
      }));
    });

    it('allows a family parent to update familyRole on a member\'s profile, but denies deleting or modifying other fields', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' },
            'bob': { role: 'non-parent', displayName: 'Bob' }
          }
        });
        await db.collection('users').doc('bob').set({
          displayName: 'Bob',
          familyId: 'fam-1',
          familyRole: 'non-parent',
          subscriptionTier: 'free'
        });
      });

      const aliceContext = testEnv.authenticatedContext('alice');
      const db = aliceContext.firestore();

      // Parent can update familyRole (and updatedAt)
      await assertSucceeds(db.collection('users').doc('bob').update({
        familyRole: 'parent'
      }));

      // Parent cannot modify displayName or subscriptionTier on another member's profile
      await assertFails(db.collection('users').doc('bob').update({
        displayName: 'Hacked Bob'
      }));

      await assertFails(db.collection('users').doc('bob').update({
        subscriptionTier: 'family'
      }));

      // Parent cannot delete another member's profile document
      await assertFails(db.collection('users').doc('bob').delete());
    });
  });

  describe('Families collection', () => {
    it('allows any authenticated user to create a family', async () => {
      const aliceContext = testEnv.authenticatedContext('alice');
      const db = aliceContext.firestore();

      await assertSucceeds(db.collection('families').doc('fam-1').set({
        name: 'The Simpsons',
        members: {
          'alice': { role: 'parent', displayName: 'Alice' }
        }
      }));
    });

    it('allows family members to read their family document', async () => {
      // Seed family
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' }
          }
        });
      });

      const aliceContext = testEnv.authenticatedContext('alice');
      const db = aliceContext.firestore();
      await assertSucceeds(db.collection('families').doc('fam-1').get());
    });

    it('denies non-members from reading a family document', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' }
          }
        });
      });

      const bobContext = testEnv.authenticatedContext('bob');
      const db = bobContext.firestore();
      await assertFails(db.collection('families').doc('fam-1').get());
    });

    it('allows an invited user to accept an invite by adding themselves to family members', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' }
          }
        });
      });

      // Bob wants to join (Bob is not currently in the family)
      const bobContext = testEnv.authenticatedContext('bob');
      const db = bobContext.firestore();

      // This is the update operation that would have crashed the rules evaluator
      // if using `resource.data.members[request.auth.uid]` because bob is not in members.
      // Now it should pass the rules check because:
      // bob (request.auth.uid) is in request.resource.data.members, and not in resource.data.members.
      await assertSucceeds(
        db.collection('families').doc('fam-1').update({
          'members.bob': { role: 'non-parent', displayName: 'Bob' }
        })
      );
    });

    it('allows the sole remaining member or a parent to delete the family document, but denies a non-parent when multiple members exist', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-multi').set({
          name: 'Multi Family',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' },
            'bob': { role: 'non-parent', displayName: 'Bob' }
          }
        });
        await db.collection('families').doc('fam-sole').set({
          name: 'Sole Family',
          members: {
            'bob': { role: 'non-parent', displayName: 'Bob' }
          }
        });
      });

      const bobDb = testEnv.authenticatedContext('bob').firestore();
      const charlieDb = testEnv.authenticatedContext('charlie').firestore();

      // Non-member cannot delete
      await assertFails(charlieDb.collection('families').doc('fam-sole').delete());
      // Non-parent in multi-member family cannot delete
      await assertFails(bobDb.collection('families').doc('fam-multi').delete());
      // Sole remaining member can delete their family document
      await assertSucceeds(bobDb.collection('families').doc('fam-sole').delete());
    });

    it('denies non-parents from escalating their role or removing other members, while allowing metadata updates and self-removal', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' },
            'bob': { role: 'non-parent', displayName: 'Bob' }
          }
        });
      });

      const bobDb = testEnv.authenticatedContext('bob').firestore();
      const charlieDb = testEnv.authenticatedContext('charlie').firestore();

      // Bob (non-parent) cannot escalate own role to parent
      await assertFails(
        bobDb.collection('families').doc('fam-1').update({
          'members.bob.role': 'parent'
        })
      );

      // Bob (non-parent) cannot modify another member's entry
      await assertFails(
        bobDb.collection('families').doc('fam-1').update({
          'members.alice.role': 'non-parent'
        })
      );

      // Charlie (joining user) cannot overwrite existing members map to remove Alice/Bob
      await assertFails(
        charlieDb.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'charlie': { role: 'parent', displayName: 'Charlie' }
          }
        })
      );

      // Bob (non-parent) can update own metadata while keeping role unchanged
      await assertSucceeds(
        bobDb.collection('families').doc('fam-1').update({
          'members.bob': { role: 'non-parent', displayName: 'Bob Updated', timeZone: 'UTC' }
        })
      );
    });
  });

  describe('Invites collection', () => {
    it('allows a family parent to create an invite', async () => {
      // Seed the family with alice as parent
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' }
          }
        });
      });

      const aliceContext = testEnv.authenticatedContext('alice', { email: 'alice@example.com' });
      const db = aliceContext.firestore();

      await assertSucceeds(
        db.collection('invites').doc('invite-1').set({
          familyId: 'fam-1',
          familyName: 'The Simpsons',
          fromEmail: 'alice@example.com',
          toEmail: 'bob@example.com',
          role: 'non-parent',
          status: 'pending'
        })
      );
    });

    it('denies a non-parent from creating an invite', async () => {
      // Seed the family with bob as non-parent
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'bob': { role: 'non-parent', displayName: 'Bob' }
          }
        });
      });

      const bobContext = testEnv.authenticatedContext('bob', { email: 'bob@example.com' });
      const db = bobContext.firestore();

      await assertFails(
        db.collection('invites').doc('invite-1').set({
          familyId: 'fam-1',
          familyName: 'The Simpsons',
          fromEmail: 'bob@example.com',
          toEmail: 'alice@example.com',
          role: 'non-parent',
          status: 'pending'
        })
      );
    });
  });

  describe('Instances collection', () => {
    it('allows a user to read and write their own private instances', async () => {
      const aliceContext = testEnv.authenticatedContext('alice');
      const db = aliceContext.firestore();

      await assertSucceeds(db.collection('users').doc('alice').collection('instances').doc('inst-1').set({
        title: 'Alice Task'
      }));

      await assertSucceeds(db.collection('users').doc('alice').collection('instances').doc('inst-1').get());
    });

    it('denies a user from writing to another user\'s private instances', async () => {
      const aliceContext = testEnv.authenticatedContext('alice');
      const db = aliceContext.firestore();

      await assertFails(db.collection('users').doc('bob').collection('instances').doc('inst-1').set({
        title: 'Bob Clone Task'
      }));
    });

    it('allows family members to read, create and update family instances, but only parents to delete', async () => {
      // Seed family
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' },
            'bob': { role: 'non-parent', displayName: 'Bob' }
          }
        });
      });

      // Alice (parent)
      const aliceContext = testEnv.authenticatedContext('alice');
      const aliceDb = aliceContext.firestore();

      // Bob (non-parent)
      const bobContext = testEnv.authenticatedContext('bob');
      const bobDb = bobContext.firestore();

      // Create instance (Bob can create)
      await assertSucceeds(bobDb.collection('families').doc('fam-1').collection('instances').doc('inst-1').set({
        title: 'Clean room'
      }));

      // Read instance (Alice can read)
      await assertSucceeds(aliceDb.collection('families').doc('fam-1').collection('instances').doc('inst-1').get());

      // Update instance (Bob can update)
      await assertSucceeds(bobDb.collection('families').doc('fam-1').collection('instances').doc('inst-1').update({
        status: 'completed'
      }));

      // Delete instance: Bob (non-parent) fails
      await assertFails(bobDb.collection('families').doc('fam-1').collection('instances').doc('inst-1').delete());

      // Delete instance: Alice (parent) succeeds
      await assertSucceeds(aliceDb.collection('families').doc('fam-1').collection('instances').doc('inst-1').delete());
    });
  });

  describe('Recipes collection', () => {
    it('allows a user to read and write their own private recipes', async () => {
      const aliceContext = testEnv.authenticatedContext('alice');
      const db = aliceContext.firestore();

      await assertSucceeds(db.collection('users').doc('alice').collection('recipes').doc('recipe-1').set({
        title: 'Pancakes',
        servings: 4
      }));

      await assertSucceeds(db.collection('users').doc('alice').collection('recipes').doc('recipe-1').get());
    });

    it('denies a user from writing to another user\'s private recipes', async () => {
      const aliceContext = testEnv.authenticatedContext('alice');
      const db = aliceContext.firestore();

      await assertFails(db.collection('users').doc('bob').collection('recipes').doc('recipe-1').set({
        title: 'Waffles'
      }));
    });

    it('allows family members to read and write family recipes', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' },
            'bob': { role: 'non-parent', displayName: 'Bob' }
          }
        });
      });

      const aliceContext = testEnv.authenticatedContext('alice');
      const aliceDb = aliceContext.firestore();
      const bobContext = testEnv.authenticatedContext('bob');
      const bobDb = bobContext.firestore();

      // Bob creates recipe
      await assertSucceeds(bobDb.collection('families').doc('fam-1').collection('recipes').doc('recipe-1').set({
        title: 'Family Pasta'
      }));

      // Alice reads recipe
      await assertSucceeds(aliceDb.collection('families').doc('fam-1').collection('recipes').doc('recipe-1').get());

      // Alice updates recipe
      await assertSucceeds(aliceDb.collection('families').doc('fam-1').collection('recipes').doc('recipe-1').update({
        servings: 6
      }));
    });
  });

  describe('History collection', () => {
    it('allows a user to read and write their own private history entries', async () => {
      const aliceContext = testEnv.authenticatedContext('alice');
      const db = aliceContext.firestore();

      await assertSucceeds(db.collection('users').doc('alice').collection('history').doc('delta-1').set({
        action: 'taskCompleted',
        taskId: 'task-123',
        expiresAt: new Date(Date.now() + 90 * 24 * 60 * 60 * 1000)
      }));

      await assertSucceeds(db.collection('users').doc('alice').collection('history').doc('delta-1').get());
    });

    it('denies a user from reading or writing another user\'s private history entries', async () => {
      const aliceContext = testEnv.authenticatedContext('alice');
      const db = aliceContext.firestore();

      await assertFails(db.collection('users').doc('bob').collection('history').doc('delta-1').set({
        action: 'taskCompleted',
        taskId: 'task-123'
      }));

      await assertFails(db.collection('users').doc('bob').collection('history').doc('delta-1').get());
    });

    it('allows family members to read and create family history, but denies update and delete (append-only)', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' },
            'bob': { role: 'non-parent', displayName: 'Bob' }
          }
        });
      });

      const aliceContext = testEnv.authenticatedContext('alice');
      const aliceDb = aliceContext.firestore();
      const bobContext = testEnv.authenticatedContext('bob');
      const bobDb = bobContext.firestore();

      // Bob creates family history entry
      await assertSucceeds(bobDb.collection('families').doc('fam-1').collection('history').doc('delta-1').set({
        action: 'familyTaskCompleted',
        taskId: 'task-fam-1',
        expiresAt: new Date(Date.now() + 90 * 24 * 60 * 60 * 1000)
      }));

      // Alice reads family history entry
      await assertSucceeds(aliceDb.collection('families').doc('fam-1').collection('history').doc('delta-1').get());

      // Alice tries to update history entry (denied: append-only)
      await assertFails(aliceDb.collection('families').doc('fam-1').collection('history').doc('delta-1').update({
        action: 'tampered'
      }));

      // Alice (parent) tries to delete history entry (denied: append-only for clients)
      await assertFails(aliceDb.collection('families').doc('fam-1').collection('history').doc('delta-1').delete());
    });
  });

  describe('Labels collection', () => {
    it('allows a user to read and write their own personal labels', async () => {
      const aliceContext = testEnv.authenticatedContext('alice');
      const db = aliceContext.firestore();

      await assertSucceeds(db.collection('users').doc('alice').collection('labels').doc('label-1').set({
        name: 'Work',
        colorKey: 'coral',
        iconKey: 'tag'
      }));

      await assertSucceeds(db.collection('users').doc('alice').collection('labels').doc('label-1').get());

      await assertSucceeds(db.collection('users').doc('alice').collection('labels').doc('label-1').update({
        name: 'Office'
      }));

      await assertSucceeds(db.collection('users').doc('alice').collection('labels').doc('label-1').delete());
    });

    it('denies a user from reading or writing another user\'s personal labels', async () => {
      const aliceContext = testEnv.authenticatedContext('alice');
      const db = aliceContext.firestore();

      await assertFails(db.collection('users').doc('bob').collection('labels').doc('label-1').set({
        name: 'Bob Label',
        colorKey: 'coral',
        iconKey: 'tag'
      }));

      await assertFails(db.collection('users').doc('bob').collection('labels').doc('label-1').get());
    });

    it('allows family members to read family labels, but only parents to create, update, or delete', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' },
            'bob': { role: 'non-parent', displayName: 'Bob' }
          }
        });
      });

      const aliceContext = testEnv.authenticatedContext('alice');
      const aliceDb = aliceContext.firestore();
      const bobContext = testEnv.authenticatedContext('bob');
      const bobDb = bobContext.firestore();

      // Bob (non-parent) tries to create family label (denied)
      await assertFails(bobDb.collection('families').doc('fam-1').collection('labels').doc('label-1').set({
        name: 'Family Chores'
      }));

      // Alice (parent) creates family label (allowed)
      await assertSucceeds(aliceDb.collection('families').doc('fam-1').collection('labels').doc('label-1').set({
        name: 'Family Chores'
      }));

      // Bob (family member, non-parent) reads family label (allowed)
      await assertSucceeds(bobDb.collection('families').doc('fam-1').collection('labels').doc('label-1').get());

      // Bob (non-parent) tries to update family label (denied)
      await assertFails(bobDb.collection('families').doc('fam-1').collection('labels').doc('label-1').update({
        name: 'Updated Chores'
      }));

      // Bob (non-parent) tries to delete family label (denied)
      await assertFails(bobDb.collection('families').doc('fam-1').collection('labels').doc('label-1').delete());

      // Alice (parent) updates family label (allowed)
      await assertSucceeds(aliceDb.collection('families').doc('fam-1').collection('labels').doc('label-1').update({
        name: 'Updated Chores'
      }));

      // Alice (parent) deletes family label (allowed)
      await assertSucceeds(aliceDb.collection('families').doc('fam-1').collection('labels').doc('label-1').delete());
    });

    it('denies non-members from reading or writing family labels', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' }
          }
        });
        await db.collection('families').doc('fam-1').collection('labels').doc('label-1').set({
          name: 'Family Chores'
        });
      });

      const charlieContext = testEnv.authenticatedContext('charlie');
      const charlieDb = charlieContext.firestore();

      await assertFails(charlieDb.collection('families').doc('fam-1').collection('labels').doc('label-1').get());
      await assertFails(charlieDb.collection('families').doc('fam-1').collection('labels').doc('label-1').set({
        name: 'Charlie Label'
      }));
    });
  });

  describe('Tasks collection', () => {
    it('allows family parents to update labelIds on family tasks, but denies non-parents', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' },
            'bob': { role: 'non-parent', displayName: 'Bob' }
          }
        });
        await db.collection('families').doc('fam-1').collection('tasks').doc('task-1').set({
          title: 'Clean garage',
          description: 'Sweep and organize',
          isFamily: true,
          labelIds: ['label-chore']
        });
      });

      const aliceContext = testEnv.authenticatedContext('alice');
      const aliceDb = aliceContext.firestore();
      const bobContext = testEnv.authenticatedContext('bob');
      const bobDb = bobContext.firestore();

      // Bob (non-parent) tries to update labelIds (denied)
      await assertFails(bobDb.collection('families').doc('fam-1').collection('tasks').doc('task-1').update({
        labelIds: ['label-chore', 'label-urgent']
      }));

      // Alice (parent) updates labelIds (allowed)
      await assertSucceeds(aliceDb.collection('families').doc('fam-1').collection('tasks').doc('task-1').update({
        labelIds: ['label-chore', 'label-urgent']
      }));
    });

    it('denies unauthenticated users from updating labelIds on family tasks', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' }
          }
        });
        await db.collection('families').doc('fam-1').collection('tasks').doc('task-1').set({
          title: 'Clean garage',
          description: 'Sweep and organize',
          isFamily: true,
          labelIds: ['label-chore']
        });
      });

      const unauthenticatedContext = testEnv.unauthenticatedContext();
      const unauthenticatedDb = unauthenticatedContext.firestore();

      await assertFails(unauthenticatedDb.collection('families').doc('fam-1').collection('tasks').doc('task-1').update({
        labelIds: ['label-chore', 'label-urgent']
      }));
    });

    it('denies non-parents from modifying restricted fields or reassigning tasks, while allowing clearing own assignedUserId', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' },
            'bob': { role: 'non-parent', displayName: 'Bob' }
          }
        });
        await db.collection('families').doc('fam-1').collection('tasks').doc('task-1').set({
          title: 'Clean garage',
          description: 'Sweep and organize',
          isFamily: true,
          schedules: [{ type: 'recurring', daysOfWeek: [1] }],
          workflowType: 'standard',
          skipIfNoCapacity: false,
          assignedUserId: 'bob'
        });
      });

      const bobContext = testEnv.authenticatedContext('bob');
      const bobDb = bobContext.firestore();

      // Non-parent cannot modify schedules, workflowType, or skipIfNoCapacity
      await assertFails(bobDb.collection('families').doc('fam-1').collection('tasks').doc('task-1').update({
        schedules: [{ type: 'oneOff' }]
      }));

      await assertFails(bobDb.collection('families').doc('fam-1').collection('tasks').doc('task-1').update({
        workflowType: 'meal'
      }));

      await assertFails(bobDb.collection('families').doc('fam-1').collection('tasks').doc('task-1').update({
        skipIfNoCapacity: true
      }));

      // Non-parent cannot reassign task to someone else
      await assertFails(bobDb.collection('families').doc('fam-1').collection('tasks').doc('task-1').update({
        assignedUserId: 'alice'
      }));

      // Departing non-parent CAN clear their own assignedUserId (assignedUserId: null)
      await assertSucceeds(bobDb.collection('families').doc('fam-1').collection('tasks').doc('task-1').update({
        assignedUserId: null
      }));
    });

    it('safely denies deleting a family task with an empty schedules array for a non-parent', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' },
            'bob': { role: 'non-parent', displayName: 'Bob' }
          }
        });
        await db.collection('families').doc('fam-1').collection('tasks').doc('task-empty-sched').set({
          title: 'Task without schedules',
          isFamily: true,
          schedules: []
        });
      });

      const bobContext = testEnv.authenticatedContext('bob');
      const bobDb = bobContext.firestore();

      await assertFails(bobDb.collection('families').doc('fam-1').collection('tasks').doc('task-empty-sched').delete());
    });
  });

  describe('User Devices (FCM Tokens) & Family Help Requests', () => {
    it('allows users to read/write only their own device tokens and denies family/other users', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('users').doc('alice').set({ familyId: 'fam-1' });
        await db.collection('users').doc('bob').set({ familyId: 'fam-1' });
        await db.collection('users').doc('alice').collection('devices').doc('dev-1').set({
          fcmToken: 'tok-alice',
          platform: 'android'
        });
      });

      const aliceDb = testEnv.authenticatedContext('alice').firestore();
      const bobDb = testEnv.authenticatedContext('bob').firestore();

      await assertSucceeds(aliceDb.collection('users').doc('alice').collection('devices').doc('dev-1').get());
      await assertSucceeds(aliceDb.collection('users').doc('alice').collection('devices').doc('dev-2').set({
        fcmToken: 'tok-alice-2',
        platform: 'ios'
      }));

      // Same-family member Bob cannot read or write Alice's device tokens
      await assertFails(bobDb.collection('users').doc('alice').collection('devices').doc('dev-1').get());
      await assertFails(bobDb.collection('users').doc('alice').collection('devices').doc('dev-1').set({
        fcmToken: 'spoofed'
      }));
    });

    it('allows family members to read helpRequests and requester to cancel pending, while denying direct create/accept/delete', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('families').doc('fam-1').set({
          name: 'The Simpsons',
          members: {
            'alice': { role: 'parent', displayName: 'Alice' },
            'bob': { role: 'parent', displayName: 'Bob' }
          }
        });
        await db.collection('families').doc('fam-1').collection('helpRequests').doc('hr-1').set({
          instanceId: 'I-1',
          scheduleId: 'S-1',
          taskTitle: 'Prep Dinner',
          requestedByUserId: 'alice',
          targetUserId: 'bob',
          status: 'pending'
        });
      });

      const aliceDb = testEnv.authenticatedContext('alice').firestore();
      const bobDb = testEnv.authenticatedContext('bob').firestore();
      const outsiderDb = testEnv.authenticatedContext('charlie').firestore();

      // Family members can read; outsider cannot
      await assertSucceeds(aliceDb.collection('families').doc('fam-1').collection('helpRequests').doc('hr-1').get());
      await assertSucceeds(bobDb.collection('families').doc('fam-1').collection('helpRequests').doc('hr-1').get());
      await assertFails(outsiderDb.collection('families').doc('fam-1').collection('helpRequests').doc('hr-1').get());

      // Direct client create is denied (must use Cloud Function)
      await assertFails(aliceDb.collection('families').doc('fam-1').collection('helpRequests').doc('hr-2').set({
        requestedByUserId: 'alice',
        targetUserId: 'bob',
        status: 'pending'
      }));

      // Target cannot directly set status to accepted on client (must use respondPartnerHelp Cloud Function)
      await assertFails(bobDb.collection('families').doc('fam-1').collection('helpRequests').doc('hr-1').update({
        status: 'accepted'
      }));

      // Requester cannot directly set status to accepted or tamper with targetUserId/taskTitle while cancelling
      await assertFails(aliceDb.collection('families').doc('fam-1').collection('helpRequests').doc('hr-1').update({
        status: 'accepted'
      }));
      await assertFails(aliceDb.collection('families').doc('fam-1').collection('helpRequests').doc('hr-1').update({
        status: 'cancelled',
        taskTitle: 'Tampered Title'
      }));
      await assertFails(aliceDb.collection('families').doc('fam-1').collection('helpRequests').doc('hr-1').update({
        status: 'cancelled',
        targetUserId: 'charlie'
      }));

      // Requester can cancel their own pending request
      await assertSucceeds(aliceDb.collection('families').doc('fam-1').collection('helpRequests').doc('hr-1').update({
        status: 'cancelled',
        respondedAt: '2026-12-28T17:00:00.000Z'
      }));

      // Cannot re-update an already resolved (cancelled) request
      await assertFails(aliceDb.collection('families').doc('fam-1').collection('helpRequests').doc('hr-1').update({
        status: 'cancelled',
        respondedAt: '2026-12-28T17:05:00.000Z'
      }));

      // Delete is denied
      await assertFails(aliceDb.collection('families').doc('fam-1').collection('helpRequests').doc('hr-1').delete());
    });

    it('allows users to read and delete their own oauthTokens while denying create/update, cross-user access, and backend-only OAuth/MCP collections', async () => {
      await seedData(async (context) => {
        const db = context.firestore();
        await db.collection('users').doc('alice').set({ familyId: 'fam-1' });
        await db.collection('users').doc('bob').set({ familyId: 'fam-1' });
        await db.collection('users').doc('alice').collection('oauthTokens').doc('tok-1').set({
          clientName: 'Gemini',
          scopes: ['mcp:read', 'mcp:write'],
          revoked: false
        });
        await db.collection('oauthClients').doc('cli-1').set({ clientName: 'Gemini' });
        await db.collection('oauthAuthRequests').doc('req-1').set({ clientId: 'cli-1' });
        await db.collection('oauthCodes').doc('code-1').set({ uid: 'alice' });
        await db.collection('oauthTokenLookup').doc('hash-1').set({ uid: 'alice', tokenId: 'tok-1' });
        await db.collection('oauthRefreshLookup').doc('rhash-1').set({ uid: 'alice', tokenId: 'tok-1' });
        await db.collection('mcpProposals').doc('prop-1').set({ uid: 'alice' });
      });

      const aliceDb = testEnv.authenticatedContext('alice').firestore();
      const bobDb = testEnv.authenticatedContext('bob').firestore();

      // Self read is allowed; self create/update are denied
      await assertSucceeds(aliceDb.collection('users').doc('alice').collection('oauthTokens').doc('tok-1').get());
      await assertFails(aliceDb.collection('users').doc('alice').collection('oauthTokens').doc('tok-2').set({
        clientName: 'Forged'
      }));
      await assertFails(aliceDb.collection('users').doc('alice').collection('oauthTokens').doc('tok-1').update({
        scopes: ['mcp:read', 'mcp:write', 'mcp:partner_help']
      }));

      // Same-family member Bob cannot read or delete Alice's oauthTokens
      await assertFails(bobDb.collection('users').doc('alice').collection('oauthTokens').doc('tok-1').get());
      await assertFails(bobDb.collection('users').doc('alice').collection('oauthTokens').doc('tok-1').delete());

      // Self delete (revoke) is allowed
      await assertSucceeds(aliceDb.collection('users').doc('alice').collection('oauthTokens').doc('tok-1').delete());

      // Backend-only collections are completely inaccessible from clients
      for (const [col, docId] of [
        ['oauthClients', 'cli-1'],
        ['oauthAuthRequests', 'req-1'],
        ['oauthCodes', 'code-1'],
        ['oauthTokenLookup', 'hash-1'],
        ['oauthRefreshLookup', 'rhash-1'],
        ['mcpProposals', 'prop-1']
      ]) {
        await assertFails(aliceDb.collection(col).doc(docId).get());
        await assertFails(aliceDb.collection(col).doc('new-doc').set({ x: 1 }));
      }
    });
  });
});
