// Frame-stepped verification using standard OpenXR action and space queries.
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>

static uint32_t *cursor;
static XrActionSet actionSet;
static XrSpace reference, hands[2][2];
static XrAction controls[2][7];

static XrPath replayPath(XrInstance instance, const char *name)
{
    XrPath path;
    CHECK(xrStringToPath(instance, name, &path));
    return path;
}

static void setupReplay(XrInstance instance, XrSession session)
{
    int fd = open(getenv("REMOTE_REPLAY_CURSOR"), O_RDWR);
    if (fd < 0) fail("Missing replay cursor.");
    cursor = mmap(NULL, sizeof(*cursor), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (cursor == MAP_FAILED) fail("Cannot map replay cursor.");
    XrActionSetCreateInfo info = {.type = XR_TYPE_ACTION_SET_CREATE_INFO,
        .actionSetName = "replay", .localizedActionSetName = "Replay"};
    CHECK(xrCreateActionSet(instance, &info, &actionSet));
    const char *suffix[] = {"grip/pose","aim/pose","trigger/value","squeeze/value","thumbstick","a/click","b/click"};
    XrActionType types[] = {XR_ACTION_TYPE_POSE_INPUT, XR_ACTION_TYPE_POSE_INPUT,
        XR_ACTION_TYPE_FLOAT_INPUT, XR_ACTION_TYPE_FLOAT_INPUT, XR_ACTION_TYPE_VECTOR2F_INPUT,
        XR_ACTION_TYPE_BOOLEAN_INPUT, XR_ACTION_TYPE_BOOLEAN_INPUT};
    XrActionSuggestedBinding bindings[14];
    for (int h = 0; h < 2; h++) {
        for (int i = 0; i < 7; i++) {
            XrActionCreateInfo ci = {.type = XR_TYPE_ACTION_CREATE_INFO, .actionType = types[i]};
            snprintf(ci.actionName, sizeof(ci.actionName), "input_%d_%d", h, i);
            snprintf(ci.localizedActionName, sizeof(ci.localizedActionName), "Input %d %d", h, i);
            CHECK(xrCreateAction(actionSet, &ci, &controls[h][i]));
            char path[128];
            const char *input = suffix[i];
#ifdef TXR_REPLAY_TOUCH
            if (h == 0 && i >= 5) input = i == 5 ? "x/click" : "y/click";
#endif
            snprintf(path, sizeof(path), "/user/hand/%s/input/%s", h ? "right" : "left", input);
            bindings[h*7+i] = (XrActionSuggestedBinding){controls[h][i], replayPath(instance, path)};
        }
    }
#ifdef TXR_REPLAY_TOUCH
    const char *profile = "/interaction_profiles/oculus/touch_controller";
#else
    const char *profile = "/interaction_profiles/valve/index_controller";
#endif
    CHECK(xrSuggestInteractionProfileBindings(instance, &(XrInteractionProfileSuggestedBinding){
        .type = XR_TYPE_INTERACTION_PROFILE_SUGGESTED_BINDING,
        .interactionProfile = replayPath(instance, profile),
        .countSuggestedBindings = 14, .suggestedBindings = bindings}));
    CHECK(xrAttachSessionActionSets(session, &(XrSessionActionSetsAttachInfo){
        .type = XR_TYPE_SESSION_ACTION_SETS_ATTACH_INFO, .countActionSets = 1, .actionSets = &actionSet}));
    CHECK(xrCreateReferenceSpace(session, &(XrReferenceSpaceCreateInfo){
        .type = XR_TYPE_REFERENCE_SPACE_CREATE_INFO, .referenceSpaceType = XR_REFERENCE_SPACE_TYPE_VIEW,
        .poseInReferenceSpace = {.orientation.w = 1}}, &reference));
    for (int h = 0; h < 2; h++)
        for (int i = 0; i < 2; i++)
            CHECK(xrCreateActionSpace(session, &(XrActionSpaceCreateInfo){
                .type = XR_TYPE_ACTION_SPACE_CREATE_INFO, .action = controls[h][i],
                .poseInActionSpace = {.orientation.w = 1}}, &hands[h][i]));
}

static void printLocation(XrSpace space, XrSpace stageSpace, XrTime time)
{
    XrSpaceLocation loc = {.type = XR_TYPE_SPACE_LOCATION};
    CHECK(xrLocateSpace(space, stageSpace, time, &loc));
    XrSpaceLocationFlags valid = XR_SPACE_LOCATION_ORIENTATION_VALID_BIT | XR_SPACE_LOCATION_POSITION_VALID_BIT;
    if ((loc.locationFlags & valid) != valid) fail("Replay pose unavailable.");
    XrQuaternionf q = loc.pose.orientation;
    XrVector3f p = loc.pose.position;
    printf(" %.8f %.8f %.8f %.8f %.8f %.8f %.8f", q.x,q.y,q.z,q.w,p.x,p.y,p.z);
}

static void observeReplay(XrSession session, XrSpace stageSpace, XrTime time, unsigned index)
{
    XrActiveActionSet active = {actionSet, XR_NULL_PATH};
    CHECK(xrSyncActions(session, &(XrActionsSyncInfo){.type = XR_TYPE_ACTIONS_SYNC_INFO,
        .countActiveActionSets = 1, .activeActionSets = &active}));
    printf("replay=%u", index);
    printLocation(reference, stageSpace, time);
    for (int h = 0; h < 2; h++) {
        for (int i = 0; i < 2; i++) printLocation(hands[h][i], stageSpace, time);
        for (int i = 2; i < 7; i++) {
            XrActionStateGetInfo get = {.type = XR_TYPE_ACTION_STATE_GET_INFO, .action = controls[h][i]};
            if (i < 4) {
                XrActionStateFloat value = {.type = XR_TYPE_ACTION_STATE_FLOAT};
                CHECK(xrGetActionStateFloat(session, &get, &value));
                if (!value.isActive) fail("Inactive replay float action.");
                printf(" %.8f", value.currentState);
            } else if (i == 4) {
                XrActionStateVector2f value = {.type = XR_TYPE_ACTION_STATE_VECTOR2F};
                CHECK(xrGetActionStateVector2f(session, &get, &value));
                if (!value.isActive) fail("Inactive replay stick.");
                printf(" %.8f %.8f", value.currentState.x, value.currentState.y);
            } else {
                XrActionStateBoolean value = {.type = XR_TYPE_ACTION_STATE_BOOLEAN};
                CHECK(xrGetActionStateBoolean(session, &get, &value));
                if (!value.isActive) fail("Inactive replay button.");
                printf(" %u", value.currentState);
            }
        }
    }
    XrView eyes[2] = {{.type = XR_TYPE_VIEW}, {.type = XR_TYPE_VIEW}};
    XrViewState state = {.type = XR_TYPE_VIEW_STATE};
    uint32_t count;
    CHECK(xrLocateViews(session, &(XrViewLocateInfo){.type = XR_TYPE_VIEW_LOCATE_INFO,
        .viewConfigurationType = XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
        .displayTime = time, .space = reference}, &state, 2, &count, eyes));
    if (count != 2) fail("Missing replay view.");
    for (int i = 0; i < 2; i++) {
        XrQuaternionf q = eyes[i].pose.orientation;
        XrVector3f p = eyes[i].pose.position;
        XrFovf f = eyes[i].fov;
        printf(" %.8f %.8f %.8f %.8f %.8f %.8f %.8f %.8f %.8f %.8f %.8f",
               q.x,q.y,q.z,q.w,p.x,p.y,p.z,f.angleLeft,f.angleRight,f.angleUp,f.angleDown);
    }
    printf("\n");
}

static void closeReplay(void)
{
    munmap(cursor, sizeof(*cursor));
    CHECK(xrDestroySpace(reference));
    for (int h = 0; h < 2; h++)
        for (int i = 0; i < 2; i++) CHECK(xrDestroySpace(hands[h][i]));
    CHECK(xrDestroyActionSet(actionSet));
}
