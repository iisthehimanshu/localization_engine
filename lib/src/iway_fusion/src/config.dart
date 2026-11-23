/// All tunable constants in one place (same names and defaults as the
/// Python `FusionConfig`, in camelCase).
///
/// Units: metres / seconds / dBm unless the name ends in `Px`.
/// `mPerPx` is overwritten by the engine from the beacons' GPS coordinates.
class FusionConfig {
  // ── Map scale ──────────────────────────────────────────────────────────────
  double mPerPx = 0.305;

  // ── BLE window / centroid ──────────────────────────────────────────────────
  double windowS = 6.0; // the longest window when adaptive
  bool adaptiveWindow = true; // shorten the window on phones that scan often (less lag)
  double windowMinS = 3.0; // ... never shorter than this
  double windowTargetReads = 3.0; // ... long enough for this many reads of the most-heard beacon
  double windowRateS = 20.0; // ... scan rate measured over this long
  double recencyDecayDbPerS = 2.0;
  double softmaxTemp = 3.0;
  int topN = 3;
  double rssiMin = -105.0;
  double rssiMax = -35.0;
  double rssiOffset = 0.0;
  double sparsePenalty1 = 4.0;
  double sparsePenalty2 = 2.0;
  double continuityBonus = 0.5;

  // ── BLE-core robustness ────────────────────────────────────────────────────
  bool robustRssi = true; // A3: a single multipath spike can't set a beacon's level
  String robustMode = 'clip'; // 'clip' | 'percentile'
  double robustPercentile = 75.0;
  double spikeClipDb = 3.0;
  bool spatialOutlierReject = true; // R2: drop beacons far from the main cluster
  double outlierRadiusM = 25.0;
  bool scanGapHold = true; // R3: no BLE update while scans have stopped
  double scanGapS = 3.0;
  bool autoDeviceOffset = false; // A2: set deviceRefPeakDbm per venue first
  double deviceRefPeakDbm = -64.0;
  int deviceOffsetMinCrossings = 5;
  double deviceOffsetMaxDb = 10.0;

  // ── BLE-only smoothing ─────────────────────────────────────────────────────
  double emaAlphaWalking = 0.55;
  double emaAlphaStatic = 0.25;
  double maxJumpWalkingM = 9.0;
  double maxJumpStaticM = 1.0;
  double motionShiftM = 2.0;
  double motionWindowS = 3.0;

  // ── Floor selection ────────────────────────────────────────────────────────
  int? fixedFloor;
  double floorMargin = 0.35;
  int floorStreak = 3;
  double floorOverride = 0.92;
  double floorHoldS = 12.0;
  double floorMemoryS = 45.0;
  double floorMemoryTauS = 15.0;
  double connectorRadiusM = 8.0;
  double connectorRecentS = 10.0;

  // ── Beacon crossing detection ──────────────────────────────────────────────
  double crossThresholdDbm = -72.0;
  bool useFloorPeakValley = true;
  int crossMaxRank = 2;
  double crossTrendS = 4.0;
  double crossTrendDb = 2.0;
  double crossDropDb = 5.0;
  double crossGapS = 4.0;
  int crossMinReads = 2;
  double crossRefractoryS = 15.0;
  double crossConfirmRadiusM = 5.0;

  // ── Steps / heading ────────────────────────────────────────────────────────
  double stepLengthM = 0.65;
  double walkingRecentS = 2.5;
  double headingBaselineS = 4.0;
  double headingMinDispM = 2.0;
  double headingAlphaMin = 0.25;
  double headingAlphaMax = 0.60;
  String headingTrack = 'matched'; // direction of travel from: 'matched' (network-matched track) | 'fix' (raw BLE fix)
  String headingTrackMode = 'ble'; // ... whose matched track (BLE only: independent of the step model)
  bool magWhenWalking = false; // false: walking direction from the position track only; the compass just
  // learns its map offset and gives the heading while standing still
  double compassMaxAgeS = 2.0; // standing: show the compass (+ learned offset) if a reading is this fresh
  double compassAlpha = 0.3; // ... smoothed by this circular EMA
  bool useMagnetometer = true;
  double magOffsetAlpha = 0.08;
  int magOffsetMinSamples = 4;
  double magMaxDisagreeDeg = 60.0;
  bool graphHeadingAlign = true;
  double graphAlignRadiusM = 3.0;
  double graphAlignMaxDeg = 35.0;
  double graphAlignWeight = 0.6;

  // ── Complementary fusion ───────────────────────────────────────────────────
  double cfPullAlpha = 0.45;
  double cfStaticAlpha = 0.10;
  double cfAnchorMaxAgeS = 8.0;
  double cfMaxPullM = 24.0;
  double reanchorDriftM = 25.0;

  // ── EKF ────────────────────────────────────────────────────────────────────
  double ekfBleSigmaM = 4.5;
  double ekfQPosM = 0.9;
  double ekfQHdgDeg = 4.0;
  double ekfQScale = 0.015;
  double ekfQStaticM = 0.3;
  double ekfGateChi2 = 13.8;
  double ekfScaleMin = 0.5;
  double ekfScaleMax = 1.8;

  // ── Graph localiser (measurement for EstimatorMode.graphEkf) ───────────────
  double glSpacingM = 1.0; // candidate positions along graph edges
  double glReachM = 5.0; // max path distance moved per tick
  double glLocalM = 3.0; // region used for the output mean / mass
  String glModel = 'both'; // 'both' | 'pathloss' | 'mixture' (immune to phone offset)
  int glTopK = 8;
  double glPathLossN = 2.2;
  double glBeaconHeightM = 1.5;
  double glSigmaDb = 5.0;
  double glSigmaWeakSlope = 0.08;
  double glSigmaWeakFromDbm = -65.0;
  double glStudentNu = 3.0;
  double glLevelDbm = -62.0; // phone RSSI at 1 m: set per venue
  double glLevelSigmaDb = 15.0;
  double glLevelSigmaMinDb = 4.0;
  bool glLearnLevel = true; // refine the level from beacon crossing peaks
  int glLevelMinCrossings = 3;
  int glLevelPeaks = 15;
  double glMixTempDb = 3.0;
  double glMixSigmaM = 4.0;
  double glMixFloor = 0.2;
  double glAbsenceRadiusM = 4.0;
  double glAbsenceNats = 1.0;
  int glAbsenceFullReads = 12; // full absence penalty only with this many reads in the window
  double glTemper = 0.5;
  double glRecovery = 1e-6;
  double glMoveSigmaM = 0.6;
  double glMoveSigmaFrac = 0.25;
  double glStillSigmaM = 0.5;
  double glStillSigmaPerS = 0.3;
  double glHeadingKappa = 2.0;
  double glHeadingGateDeg = 40.0;
  double glSticky = 0.4;
  double glInitSigmaM = 8.0; // start / floor change: prior around the BLE fix (not the whole floor)
  double glInitUniform = 0.05; // ... with this share spread over the floor
  double glInject = 0.01; // each tick, mix this share of probability around the BLE fix back in
  bool glRangeWithDecayed = false; // path loss on the recency-decayed level (false: window level)
  String glMatchInput = 'graph'; // what graphEkf matches onto the network: 'graph' localiser | 'ekf'

  // ── Walkable-network output (all modes, see network.dart) ──────────────────
  bool networkOutput = true; // match every estimate onto the waypoint graph
  bool networkFeedback = true; // fused / EKF / graph EKF continue from the matched point
  double networkFeedbackMaxM = 2.0; // ... only if it is within this of the filter's own estimate
  bool networkFeedbackWalkingOnly = true; // ... and only while walking (standing, the filter keeps converging)
  double pdrAbsentS = 20.0; // no step ever reported for this long: the phone has no pedometer ...
  double nopdrSpeedMps = 1.0; // ... the filters then track BLE with this much motion per second
  double nmStepSlack = 1.5; // reach per tick = walking speed x dt x this + margin
  double nmSpeedWindowS = 4.0; // walking speed from the steps of the last few seconds
  double nmWalkMinMps = 1.0; // while walking, allow at least this speed (pedometers under-count)
  double nmMarginM = 1.0;
  double nmStillReachM = 1.0; // reach per tick when not walking
  double nmMaxSpeedMps = 2.5; // hard cap on reach per tick (+ margin)
  double nmMotionWeight = 0.5; // cost per m of |moved - expected|
  double nmStillWeight = 0.5; // ... when not walking
  double nmStillDeadbandM = 1.5; // not walking and the estimate within this of the point: hold still
  double nmSpurMaxM = 6.0; // dead-end branches up to this long are "spurs" (door stubs)
  double nmSpurPenaltyM = 2.5; // extra cost to enter a spur
  double nmCatchupGapM = 4.0; // a point elsewhere fits this much better ...
  int nmCatchupTicks = 2; // ... for this many ticks: travel there along the network at nmCatchupMps
  double nmJumpGapM = 8.0; // fits this much better ...
  int nmJumpTicks = 10; // ... for this many ticks: jump
  double nmCatchupMps = 3.0; // speed of a correction along the network
  int nmFreeTicks = 2; // ticks after a start / floor change without the reach bound
  String nmMethod = 'mht'; // 'mht': multi-hypothesis matcher | 'greedy': single point (NetworkMatcher)
  int nmHyp = 6; // hypotheses kept at once
  double nmObsSigmaM = 2.0; // spread of the estimator's raw position around the true point
  double nmMoveSigmaM = 1.0; // motion cost: moving outside [nmMoveLo x, nmStepSlack x] the step
  double nmMoveLo = 0.5; // ... distance (at least nmWalkMinMps while walking) costs 0.5 (e / sigma)^2
  double nmForget = 0.9; // cost memory per tick (0.9 ~ the last 10 s)
  double nmMergeM = 2.0; // hypotheses closer than this merge
  double nmPruneNats = 12.0; // drop hypotheses this much worse than the best
  double nmGlobalNats = 3.0; // extra cost of a new hypothesis at the best point anywhere on the floor
  double nmSwitchNats = 1.0; // output moves to another hypothesis only if this much better ...
  double nmRejumpS = 30.0; // within this long of the last such crossing (no flip-flop) ...
  double nmRejumpFactor = 2.0; // ... crossing again needs this many times nmJumpNats
  double nmJumpNats = 4.0; // ... or this much if it means crossing to an unconnected corridor
  double nmStartSpanM = 6.0; // at a start: hypotheses on every corridor within this of the best fit
  double nmSpurNats = 2.0; // entering a door stub
  double nmArrivalNats = 2.0; // turning off the corridor just after a lift / escalator
  int nmArrivalSteps = 20; // after a floor change (heading unknown), for this many steps ...
  double nmArrivalTurnPenaltyM = 3.0; // ... turning off the corridor at a junction costs this much
  double glSigmaHighM = 3.0;
  double glSigmaMediumM = 6.0;

  // ── BLE centroid on the corridors ─────────────────────────────────────────
  bool bleAnchorToNetwork = true; // centroid uses each beacon's nearest corridor point
  double bleAnchorMaxM = 6.0; // ... if within this of a corridor (else its own position)

  // ── Floor changes only via a lift / escalator / stair (transit.dart) ───────
  bool transitGate = true;
  double transitNearDbm = -80.0; // a connector's beacon this strong ...
  int transitNearRank = 3; // ... among the strongest N -> at that connector
  double transitNearM = 8.0; // or the BLE position within this of the connector node
  double transitRecentS = 120.0; // a floor change may start this long after being at a connector ...
  int transitMaxSteps = 12; // ... if no more steps were walked since (riding / waiting)
  double transitExitDbm = -80.0; // arrival: an exit connector beacon this strong ...
  int transitExitRank = 2; // ... among the strongest N
  int transitArriveSteps = 4; // or the vote wants the new floor and this many steps since boarding
  int transitAbortSteps = 10; // vote back on the departure floor + this many steps: didn't board
  double transitMaxS = 180.0; // safety net: after this the vote decides
  double transitBoardStillS = 5.0; // boarding: at most transitBoardMaxSteps steps in this long ...
  int transitBoardMaxSteps = 1; // ... (escalators / lifts carry you: the pedometer goes quiet)
  double transitBoardNearS = 20.0; // ... at a connector within this long
  int transitRearmSteps = 4; // ... and this many steps since the start / last arrival
  double transitMagHoldoffS = 10.0; // after a floor change ignore the compass this long
  double floorUnconnectedS = 30.0; // vote for another floor away from any connector: accept after this

  // ── Particle filter ────────────────────────────────────────────────────────
  int pfParticles = 200;
  double pfBleSigmaM = 4.5;
  double pfSigmaPosM = 0.35;
  double pfInjectFrac = 0.05;
  double pfSigmaHdgDeg = 6.0;
  double pfSigmaScale = 0.03;
  double pfHeadingPull = 0.5;
  double pfInitSpreadM = 4.0;
  double pfResampleEss = 0.5;
  double pfWallWeight = 0.0;
  int randomSeed = 7;

  // ── Confidence -> BLE noise scaling ────────────────────────────────────────
  double confVarHigh = 1.0;
  double confVarMedium = 2.5;
  double confVarLow = 7.0;

  // ── Map ────────────────────────────────────────────────────────────────────
  double gridResPx = 1.0;
  List<String> obstacleTypes = ['Wall', 'Piller', 'Non Walkable', 'Restricted Area'];
  double snapRadiusM = 4.0;

  // ── Engine ─────────────────────────────────────────────────────────────────
  double tickIntervalS = 1.0;
  double historyS = 30.0;

  /// Metres -> floor-plan pixels.
  double px(double metres) => metres / mPerPx;

  /// Variance multiplier for a BLE confidence label.
  double confVar(String label) {
    if (label == 'high') return confVarHigh;
    if (label == 'medium') return confVarMedium;
    return confVarLow;
  }
}
