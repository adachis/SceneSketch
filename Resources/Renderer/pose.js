import './detmath.js';
import * as THREE from './vendor/three/build/three.module.js';

const WORLD_UP = new THREE.Vector3(0, 1, 0);

/**
 * Collect bone map, cache rest quaternions/positions, and measure rig profile.
 */
export function collectBones(root) {
  const bones = new Map();
  root.traverse((obj) => {
    if (obj.isBone) {
      if (!obj.userData.restQuat) {
        obj.userData.restQuat = obj.quaternion.clone();
        obj.userData.restPos = obj.position.clone();
      }
      bones.set(obj.name, obj);
      bones.set(obj.name.replace(/\./g, ''), obj);
    }
  });
  return bones;
}

export function getBone(bones, ...names) {
  for (const name of names) {
    if (!name) continue;
    const hit = bones.get(name) || bones.get(name.replace(/\./g, ''));
    if (hit) return hit;
  }
  return null;
}

function getRigProfile(root) {
  if (root.userData.rigProfile) {
    return root.userData.rigProfile;
  }
  const bones = new Map();
  root.traverse((obj) => {
    if (obj.isBone) {
      if (!obj.userData.restQuat) {
        obj.userData.restQuat = obj.quaternion.clone();
        obj.userData.restPos = obj.position.clone();
      }
      obj.quaternion.copy(obj.userData.restQuat);
      bones.set(obj.name, obj);
    }
  });
  root.updateMatrixWorld(true);

  const rootWorldQ = new THREE.Quaternion();
  root.getWorldQuaternion(rootWorldQ);
  const rootInvQ = rootWorldQ.clone().invert();

  const wpLocal = (name) => {
    const v = new THREE.Vector3();
    const b = bones.get(name);
    if (b) b.getWorldPosition(v).applyQuaternion(rootInvQ);
    return v;
  };
  const wqWorld = (name) => {
    const q = new THREE.Quaternion();
    const b = bones.get(name);
    if (b) b.getWorldQuaternion(q);
    return q;
  };

  const pelQ = wqWorld('pelvis');
  const charLeft = new THREE.Vector3(1, 0, 0).applyQuaternion(pelQ).applyQuaternion(rootInvQ);
  charLeft.y = 0;
  if (charLeft.lengthSq() < 1e-6) charLeft.set(-1, 0, 0);
  charLeft.normalize();
  const charFwd = new THREE.Vector3().crossVectors(charLeft, WORLD_UP).normalize();

  const pPel = wpLocal('pelvis');
  const pHead = wpLocal('head');
  const restPelHeadRad = Math.atan2(pHead.clone().sub(pPel).dot(charFwd), pHead.y - pPel.y);

  const segAlign = {};
  const pairs = [
    ['upperarm_l', 'lowerarm_l'],
    ['upperarm_r', 'lowerarm_r'],
    ['lowerarm_l', 'hand_l'],
    ['lowerarm_r', 'hand_r'],
  ];
  for (const [bName, cName] of pairs) {
    const b = bones.get(bName);
    const c = bones.get(cName);
    if (!b || !c) continue;
    const bp = new THREE.Vector3();
    const cp = new THREE.Vector3();
    b.getWorldPosition(bp);
    c.getWorldPosition(cp);
    const bq = wqWorld(bName);
    const vLocal = cp.sub(bp).applyQuaternion(bq.invert()).normalize();
    if (vLocal.angleTo(new THREE.Vector3(0, 1, 0)) > 0.14) {
      segAlign[bName] = new THREE.Quaternion().setFromUnitVectors(vLocal, new THREE.Vector3(0, 1, 0));
    }
  }

  // Locate eye center in head-bone local coordinates.
  const eyeBox = new THREE.Box3();
  const ev = new THREE.Vector3();
  let foundEyes = false;
  root.traverse((obj) => {
    if (!obj.isMesh || obj.userData.isOutline) return;
    const matName = Array.isArray(obj.material)
      ? (obj.material[0]?.name || '')
      : (obj.material?.name || '');
    const isEye = obj.name.toLowerCase().includes('low-poly') || matName.toLowerCase().includes('eyes');
    if (!isEye) return;
    const pos = obj.geometry?.attributes?.position;
    if (!pos) return;
    if (obj.isSkinnedMesh) {
      obj.skeleton.update();
      for (let i = 0; i < pos.count; i++) {
        ev.fromBufferAttribute(pos, i);
        obj.applyBoneTransform(i, ev);
        ev.applyMatrix4(obj.matrixWorld);
        eyeBox.expandByPoint(ev);
        foundEyes = true;
      }
    }
  });

  let eyeLocalToHead = new THREE.Vector3(0, 0.041, 0.085);
  const headBone = bones.get('head');
  if (foundEyes && headBone) {
    const ec = new THREE.Vector3();
    eyeBox.getCenter(ec);
    const hp = new THREE.Vector3();
    const hq = new THREE.Quaternion();
    headBone.getWorldPosition(hp);
    headBone.getWorldQuaternion(hq);
    eyeLocalToHead = ec.sub(hp).applyQuaternion(hq.invert());
  }

  let armLen = 0.50;
  if (bones.has('upperarm_l') && bones.has('lowerarm_l') && bones.has('hand_l')) {
    const su = wpLocal('upperarm_l');
    const sl = wpLocal('lowerarm_l');
    const sh = wpLocal('hand_l');
    armLen = su.distanceTo(sl) + sl.distanceTo(sh);
  }

  root.userData.rigProfile = {
    bones,
    charLeft,
    charFwd,
    restPelHeadRad,
    segAlign,
    eyeLocalToHead,
    armLen,
  };
  return root.userData.rigProfile;
}

function setBoneWorldQuat(root, bone, targetWorldQuat) {
  if (!bone || !bone.parent) return;
  root.updateMatrixWorld(true);
  const parentWorldQ = new THREE.Quaternion();
  bone.parent.getWorldQuaternion(parentWorldQ);
  bone.quaternion.copy(parentWorldQ.invert().multiply(targetWorldQuat));
}

function rotateBoneWorldAxis(bone, worldAxis, deg) {
  if (!bone || Math.abs(deg) < 1e-4) return;
  bone.updateWorldMatrix(true, false);
  const parentQuat = new THREE.Quaternion();
  if (bone.parent) {
    bone.parent.getWorldQuaternion(parentQuat);
  }
  const currentWorldQuat = new THREE.Quaternion();
  bone.getWorldQuaternion(currentWorldQuat);
  const deltaWorld = new THREE.Quaternion().setFromAxisAngle(
    worldAxis.clone().normalize(),
    THREE.MathUtils.degToRad(deg)
  );
  const nextWorldQuat = deltaWorld.multiply(currentWorldQuat);
  bone.quaternion.copy(parentQuat.invert().multiply(nextWorldQuat)).normalize();
  bone.updateMatrixWorld(true);
}

function solveTwoBoneArmIK(root, bones, side, targetWristPos, poleDirWorld) {
  const upB = bones.get(`upperarm_${side}`);
  const lowB = bones.get(`lowerarm_${side}`);
  const handB = bones.get(`hand_${side}`);
  if (!upB || !lowB || !handB) return;

  root.updateMatrixWorld(true);
  const pS = new THREE.Vector3();
  const pE = new THREE.Vector3();
  const pW = new THREE.Vector3();
  upB.getWorldPosition(pS);
  lowB.getWorldPosition(pE);
  handB.getWorldPosition(pW);

  const l1 = pS.distanceTo(pE);
  const l2 = pE.distanceTo(pW);
  if (l1 < 1e-4 || l2 < 1e-4) return;

  const toTarget = targetWristPos.clone().sub(pS);
  const maxReach = (l1 + l2) * 0.985;
  const minReach = Math.abs(l1 - l2) + 0.02;
  const dist = Math.max(minReach, Math.min(maxReach, toTarget.length()));
  const dirT = toTarget.clone().normalize();

  const cosA = Math.max(-1, Math.min(1, (l1 * l1 + dist * dist - l2 * l2) / (2 * l1 * dist)));
  const sinA = Math.sqrt(Math.max(0, 1 - cosA * cosA));

  const poleOrtho = poleDirWorld.clone().sub(dirT.clone().multiplyScalar(poleDirWorld.dot(dirT)));
  if (poleOrtho.lengthSq() < 1e-6) poleOrtho.set(0, -1, 0);
  poleOrtho.normalize();

  const desiredElbow = pS.clone()
    .addScaledVector(dirT, l1 * cosA)
    .addScaledVector(poleOrtho, l1 * sinA);

  const curUpDir = pE.clone().sub(pS).normalize();
  const tgtUpDir = desiredElbow.clone().sub(pS).normalize();
  const qUpDelta = new THREE.Quaternion().setFromUnitVectors(curUpDir, tgtUpDir);
  const curUpWQ = new THREE.Quaternion();
  upB.getWorldQuaternion(curUpWQ);
  setBoneWorldQuat(root, upB, qUpDelta.multiply(curUpWQ));

  root.updateMatrixWorld(true);
  lowB.getWorldPosition(pE);
  handB.getWorldPosition(pW);
  const curLowDir = pW.clone().sub(pE).normalize();
  const tgtLowDir = targetWristPos.clone().sub(pE).normalize();
  const qLowDelta = new THREE.Quaternion().setFromUnitVectors(curLowDir, tgtLowDir);
  const curLowWQ = new THREE.Quaternion();
  lowB.getWorldQuaternion(curLowWQ);
  setBoneWorldQuat(root, lowB, qLowDelta.multiply(curLowWQ));
  root.updateMatrixWorld(true);
}

/**
 * Apply a catalog v1 pose with age-aware spine compensation, arm segment alignment,
 * two-hand binocular eye-height IK, and floor/seat grounding.
 */
// Use catalog gestures without replacing the pose's seat contact or stride.
export async function poseForMember(store, entry, member, setGroup, verifyVisibility) {
  let base = await store.getPoseData(entry);
  if (!base || base.cancelled) return base;
  if (verifyVisibility && entry.id === 'pose.sit_drive' && member.at?.spot === 'driver_seat') {
    const wheel = setGroup?.getObjectByName('steering_wheel');
    if (wheel) base = { ...base, steeringWheel: wheel };
  }
  const phoneGesture = member.upper_pose === 'pose.talk_phone' &&
    (base.contact?.hips === 'seat' || entry.group === 'locomotion' ||
      member.hold?.right === 'prop.smartphone' || member.hold?.left === 'prop.smartphone');
  const leftPhone = (phoneGesture || entry.id === 'pose.talk_phone') && member.hold?.left === 'prop.smartphone';
  if (leftPhone && (entry.id !== 'pose.talk_phone' || store.posesById.has('pose.stand_neutral'))) {
    const neutral = entry.id === 'pose.talk_phone'
      ? await store.getPoseData(store.posesById.get('pose.stand_neutral')) : base;
    if (neutral && !neutral.cancelled) return { ...neutral, upper_pose: 'pose.talk_phone', phoneSide: 'l' };
  }
  const faceGesture = (member.upper_pose === 'pose.drink_cup' && base.contact?.hips === 'seat') ||
    (['pose.drink_cup', 'pose.eat_bite'].includes(member.upper_pose) && member.hold?.right);
  const displayGesture = member.upper_pose === 'pose.hold_out_give' && member.hold?.right;
  const lightGesture = member.upper_pose === 'pose.hold_flashlight' && member.hold?.right === 'prop.flashlight' &&
    (base.contact?.hips === 'seat' || /^pose\.(?:kneel|crouch|sit_floor)/.test(entry.id));
  const shoulderGesture = member.upper_pose === 'pose.look_back_shoulder' && entry.group === 'locomotion';
  const carryGesture = member.upper_pose === 'pose.carry_box' && entry.group === 'locomotion' && member.hold?.both;
  if (!phoneGesture && !faceGesture && !displayGesture && !lightGesture && !shoulderGesture && !carryGesture) return base;
  const gestureEntry = store.posesById.get(member.upper_pose);
  if (!gestureEntry) return base;
  const gesture = await store.getPoseData(gestureEntry);
  if (!gesture || gesture.cancelled) return gesture || base;
  const rotations = { ...base.bone_rotations };
  const armBones = /^(?:clavicle|upperarm|lowerarm|hand|thumb_[0-9]+|index_[0-9]+|middle_[0-9]+|ring_[0-9]+|pinky_[0-9]+)_[lr]$/;
  const headBones = /^(?:spine_0[12]|neck_01|head)$/;
  for (const [bone, rotation] of Object.entries(gesture.bone_rotations || {})) {
    const affectsBone = shoulderGesture ? headBones.test(bone)
      : armBones.test(bone) && (carryGesture || bone.endsWith('_r'));
    if (affectsBone) rotations[bone] = rotation;
  }
  return { ...base, upper_pose: member.upper_pose, bone_rotations: rotations };
}

export function applyPose(
  root,
  poseDef,
  { seatY = null, basePosition = null, lookPitchDeg = 0, poseId = '' } = {}
) {
  const prof = getRigProfile(root);
  const { bones, charLeft, charFwd, restPelHeadRad, segAlign, eyeLocalToHead, armLen } = prof;
  const rots = poseDef ? (poseDef.bone_rotations || poseDef) : {};
  const contact = (poseDef && poseDef.contact) || {};
  const hands = (poseDef && poseDef.hands) || '';

  if (basePosition) {
    root.position.copy(basePosition);
  }
  root.updateMatrixWorld(true);

  for (const [, b] of bones.entries()) {
    if (!b.userData.restQuat) continue;
    b.quaternion.copy(b.userData.restQuat);
    const qArr = rots[b.name];
    if (qArr) {
      b.quaternion.multiply(new THREE.Quaternion(qArr[0], qArr[1], qArr[2], qArr[3]));
    }
  }
  root.updateMatrixWorld(true);

  const rootWorldQ = new THREE.Quaternion();
  root.getWorldQuaternion(rootWorldQ);
  const worldLeft = charLeft.clone().applyQuaternion(rootWorldQ).normalize();
  const worldFwd = charFwd.clone().applyQuaternion(rootWorldQ).normalize();

  const wp = (n) => {
    const v = new THREE.Vector3();
    const b = bones.get(n);
    if (b) b.getWorldPosition(v);
    return v;
  };
  const wq = (n) => {
    const q = new THREE.Quaternion();
    const b = bones.get(n);
    if (b) b.getWorldQuaternion(q);
    return q;
  };

  // Per-character spine compensation when rest mesh has thoracic kyphosis (age ~70-85).
  const excessRestRad = restPelHeadRad > 0.17 ? (restPelHeadRad - 0.063) : 0;
  if (excessRestRad > 0) {
    const pPel = wp('pelvis');
    const pHead = wp('head');
    const posedPelHeadRad = Math.atan2(pHead.clone().sub(pPel).dot(worldFwd), pHead.y - pPel.y);
    const addedBendRad = posedPelHeadRad - restPelHeadRad;

    if (contact.torso === 'floor' && posedPelHeadRad > 1.2) {
      const keepThighs = { thigh_l: wq('thigh_l'), thigh_r: wq('thigh_r') };
      const keepArms = {};
      for (const bn of ['upperarm_l', 'upperarm_r', 'lowerarm_l', 'lowerarm_r', 'hand_l', 'hand_r']) {
        if (bones.has(bn)) keepArms[bn] = wq(bn);
      }
      setBoneWorldQuat(
        root,
        bones.get('pelvis'),
        new THREE.Quaternion().setFromAxisAngle(worldLeft, -excessRestRad * 0.10).multiply(wq('pelvis'))
      );
      const ext = -excessRestRad * 0.86;
      for (const [bn, w] of [['spine_01', 0.36], ['spine_02', 0.40], ['spine_03', 0.24]]) {
        if (bones.has(bn)) {
          setBoneWorldQuat(
            root,
            bones.get(bn),
            new THREE.Quaternion().setFromAxisAngle(worldLeft, ext * w).multiply(wq(bn))
          );
        }
      }
      setBoneWorldQuat(root, bones.get('thigh_l'), keepThighs.thigh_l);
      setBoneWorldQuat(root, bones.get('thigh_r'), keepThighs.thigh_r);
      for (const [bn, qTarget] of Object.entries(keepArms)) {
        setBoneWorldQuat(root, bones.get(bn), qTarget);
      }
    } else if (contact.torso !== 'floor' && addedBendRad > 0.12) {
      const keepWorld = {};
      for (const bn of ['thigh_l', 'thigh_r', 'head', 'upperarm_l', 'upperarm_r']) {
        if (bones.has(bn)) keepWorld[bn] = wq(bn);
      }
      const reduceRad = Math.min(addedBendRad * 0.88 + 0.05, excessRestRad * 1.12);
      const chain = ['pelvis', 'spine_01', 'spine_02', 'spine_03'];
      const pitches = chain.map((bn) => {
        const qArr = rots[bn];
        if (!qArr) return 0;
        const dq = new THREE.Quaternion(qArr[0], qArr[1], qArr[2], qArr[3]);
        const ang = 2 * Math.acos(Math.min(1, Math.abs(dq.w)));
        const s = Math.sqrt(Math.max(0, 1 - dq.w * dq.w));
        const axX = s > 1e-4 ? (dq.x * (dq.w < 0 ? -1 : 1)) / s : 0;
        return Math.max(0, ang * axX);
      });
      const tot = pitches.reduce((a, b) => a + b, 0);
      if (tot > 0.05) {
        for (let i = 0; i < chain.length; i++) {
          if (pitches[i] <= 0 || !bones.has(chain[i])) continue;
          const qBack = new THREE.Quaternion().setFromAxisAngle(worldLeft, -reduceRad * (pitches[i] / tot));
          setBoneWorldQuat(root, bones.get(chain[i]), qBack.multiply(wq(chain[i])));
        }
        if (bones.has('neck_01')) {
          const qNeck = new THREE.Quaternion().setFromAxisAngle(worldLeft, reduceRad * 0.45);
          setBoneWorldQuat(root, bones.get('neck_01'), qNeck.multiply(wq('neck_01')));
        }
        for (const [bn, qTarget] of Object.entries(keepWorld)) {
          setBoneWorldQuat(root, bones.get(bn), qTarget);
        }
      }
    }
  }

  // Align deformed rest arm segments (elder rigs) so canonical limb directions match.
  for (const side of ['l', 'r']) {
    const qUp = segAlign[`upperarm_${side}`];
    const qLow = segAlign[`lowerarm_${side}`];
    const upB = bones.get(`upperarm_${side}`);
    const lowB = bones.get(`lowerarm_${side}`);
    const handB = bones.get(`hand_${side}`);
    if (qUp && upB && lowB) {
      upB.quaternion.multiply(qUp);
      lowB.quaternion.premultiply(qUp.clone().invert());
    }
    if (qLow && lowB && handB) {
      lowB.quaternion.multiply(qLow);
      handB.quaternion.premultiply(qLow.clone().invert());
    }
  }
  root.updateMatrixWorld(true);

  // Two-hand eye-height binocular alignment when hands hold near eyes.
  let usedBinocIK = false;
  if (hands === 'two-hand grip' && bones.has('head') && bones.has('middle_01_l') && bones.has('middle_01_r')) {
    const eyeC = eyeLocalToHead.clone().applyQuaternion(wq('head')).add(wp('head'));
    const palmL = wp('hand_l').add(wp('middle_01_l')).multiplyScalar(0.5);
    const palmR = wp('hand_r').add(wp('middle_01_r')).multiplyScalar(0.5);
    const palmMid = palmL.clone().add(palmR).multiplyScalar(0.5);
    if (Math.abs(palmMid.y - eyeC.y) < 0.18 && palmL.distanceTo(palmR) < 0.28) {
      usedBinocIK = true;
      if (excessRestRad > 0 && bones.has('spine_02')) {
        const keepHead = wq('head');
        const keepArms = {};
        for (const bn of ['upperarm_l', 'upperarm_r', 'lowerarm_l', 'lowerarm_r', 'hand_l', 'hand_r']) {
          if (bones.has(bn)) keepArms[bn] = wq(bn);
        }
        setBoneWorldQuat(
          root,
          bones.get('spine_02'),
          new THREE.Quaternion().setFromAxisAngle(worldLeft, -0.10).multiply(wq('spine_02'))
        );
        setBoneWorldQuat(root, bones.get('head'), keepHead);
        if (bones.has('clavicle_l')) {
          setBoneWorldQuat(
            root,
            bones.get('clavicle_l'),
            new THREE.Quaternion().setFromAxisAngle(WORLD_UP, -0.20).multiply(wq('clavicle_l'))
          );
        }
        if (bones.has('clavicle_r')) {
          setBoneWorldQuat(
            root,
            bones.get('clavicle_r'),
            new THREE.Quaternion().setFromAxisAngle(WORLD_UP, 0.20).multiply(wq('clavicle_r'))
          );
        }
        for (const [bn, qTarget] of Object.entries(keepArms)) {
          setBoneWorldQuat(root, bones.get(bn), qTarget);
        }
        root.updateMatrixWorld(true);
      }

      const eyeUpdated = eyeLocalToHead.clone().applyQuaternion(wq('head')).add(wp('head'));
      const halfSep = Math.max(0.036, Math.min(0.048, 0.030 + 0.016 * (armLen / 0.50)));
      const fwdDist = 0.078;
      const dyEye = -0.002;

      for (const [side, sgn] of [['l', 1], ['r', -1]]) {
        const keepHandQ = wq(`hand_${side}`);
        const curHandPos = wp(`hand_${side}`);
        const curMidPos = wp(`middle_01_${side}`);
        const handToPalm = curMidPos.sub(curHandPos).multiplyScalar(0.5);
        const targetPalm = eyeUpdated.clone()
          .addScaledVector(worldFwd, fwdDist)
          .addScaledVector(WORLD_UP, dyEye)
          .addScaledVector(worldLeft, sgn * halfSep);
        const targetWrist = targetPalm.sub(handToPalm);
        const pole = worldLeft.clone().multiplyScalar(sgn * 0.48)
          .addScaledVector(WORLD_UP, -0.78)
          .addScaledVector(worldFwd, 0.22);
        solveTwoBoneArmIK(root, bones, side, targetWrist, pole);
        setBoneWorldQuat(root, bones.get(`hand_${side}`), keepHandQ);
      }
      root.updateMatrixWorld(true);
    }
  }

  // Optional subtle head look pitch when not in binocular or prone floor pose.
  if (!usedBinocIK && contact.torso !== 'floor' && Math.abs(lookPitchDeg) > 0.2) {
    const pitchAxis = worldLeft.clone(); // +around left tilts head forward/down
    rotateBoneWorldAxis(bones.get('neck_01'), pitchAxis, lookPitchDeg * 0.4);
    rotateBoneWorldAxis(bones.get('head'), pitchAxis, lookPitchDeg * 0.6);
  }

  if (poseId === 'pose.talk_phone' || poseDef?.upper_pose === 'pose.talk_phone') {
    const side = poseDef?.phoneSide === 'l' ? 'l' : 'r';
    const sign = side === 'l' ? 1 : -1;
    const handName = 'hand_' + side;
    const hand = bones.get(handName);
    const head = wp('head');
    if (hand && bones.has('head')) {
      const reach = Math.max(0.67, Math.min(1.12, armLen / 0.50));
      const palm = head.clone().addScaledVector(worldLeft, sign * 0.122 * reach)
        .addScaledVector(WORLD_UP, -0.025 * reach).addScaledVector(worldFwd, 0.038);
      const handOrientation = wq(handName);
      const handToPalm = getPalmWorldPos(bones, side).sub(wp(handName));
      const pole = worldLeft.clone().multiplyScalar(sign * 0.52).addScaledVector(WORLD_UP, -0.8)
        .addScaledVector(worldFwd, 0.30);
      solveTwoBoneArmIK(root, bones, side, palm.sub(handToPalm), pole);
      setBoneWorldQuat(root, hand, handOrientation);
    }
  }

  if (['pose.drink_cup', 'pose.eat_bite'].includes(poseDef?.upper_pose || poseId) &&
      bones.has('head') && bones.has('hand_r')) {
    const target = getEyeCenterWorld(root, bones);
    const eyeToMouth = THREE.MathUtils.clamp(armLen * 0.13, 0.042, 0.074);
    const palm = target.addScaledVector(worldFwd, 0.105)
      .addScaledVector(worldLeft, -0.055).addScaledVector(WORLD_UP, -eyeToMouth);
    const handOrientation = wq('hand_r');
    const handToPalm = getPalmWorldPos(bones, 'r').sub(wp('hand_r'));
    const pole = worldLeft.clone().multiplyScalar(-0.46).addScaledVector(WORLD_UP, -0.75);
    solveTwoBoneArmIK(root, bones, 'r', palm.sub(handToPalm), pole);
    setBoneWorldQuat(root, bones.get('hand_r'), handOrientation);
  }

  // Grounding: seat thigh underside onto seatY (clamping feet above floor) or feet/body onto floor/bed Y.
  const baseFloorY = basePosition ? basePosition.y : 0;
  const isSeated = contact.hips === 'seat' && poseId !== 'pose.sit_floor';
  if (isSeated) {
    const targetSeatY = typeof seatY === 'number'
      ? seatY
      : (typeof contact.seat_height_m === 'number' ? contact.seat_height_m : 0.45);
    const thighPos = wp('thigh_l');
    const thighUnderside = thighPos.y - 0.055;
    root.position.y += targetSeatY - thighUnderside;
    const bSeat = getPosedBounds(root);
    if (Number.isFinite(bSeat.min.y) && bSeat.min.y < baseFloorY) {
      if (targetSeatY - baseFloorY >= 0.245) {
        root.position.y += baseFloorY - bSeat.min.y;
      } else {
        // Keep the hips on a low tread while the feet extend out over the floor.
        for (const side of ['l', 'r']) {
          const calf = bones.get(`calf_${side}`);
          const foot = bones.get(`foot_${side}`);
          if (!calf || !foot) continue;
          const ankle = wp(foot.name);
          const knee = wp(calf.name);
          const shin = ankle.clone().sub(knee);
          const length = shin.length();
          const clearance = Math.max(0.045, ankle.y - bSeat.min.y);
          if (length <= 1e-6 || ankle.y >= baseFloorY + clearance) continue;
          const rise = THREE.MathUtils.clamp(baseFloorY + clearance - knee.y, -length, length);
          const aim = worldFwd.clone().setY(0).normalize().multiplyScalar(Math.sqrt(length * length - rise * rise));
          aim.y = rise;
          const turn = new THREE.Quaternion().setFromUnitVectors(shin.normalize(), aim.normalize());
          const footDirection = wq(foot.name);
          setBoneWorldQuat(root, calf, turn.multiply(wq(calf.name)));
          setBoneWorldQuat(root, foot, footDirection);
        }
      }
    }
  } else {
    const targetSurfaceY = (contact.torso === 'floor' && typeof seatY === 'number') ? seatY : baseFloorY;
    const b = getPosedBounds(root);
    if (Number.isFinite(b.min.y)) {
      root.position.y -= b.min.y - targetSurfaceY;
    }
  }
  root.updateMatrixWorld(true);

  const wheel = poseDef?.steeringWheel;
  if (wheel) {
    wheel.updateWorldMatrix(true, true);
    const bounds = new THREE.Box3().setFromObject(wheel);
    if (!bounds.isEmpty()) {
      const center = bounds.getCenter(new THREE.Vector3());
      const width = bounds.max.x - bounds.min.x;
      for (const [side, sign] of [['l', 1], ['r', -1]]) {
        const hand = bones.get(`hand_${side}`);
        if (!hand) continue;
        const handOrientation = wq(hand.name);
        const targetPalm = center.clone().addScaledVector(worldLeft, sign * width * 0.43)
          .addScaledVector(worldFwd, -0.028).addScaledVector(WORLD_UP, width * 0.13);
        const offset = getPalmWorldPos(bones, side).sub(wp(hand.name));
        const pole = worldLeft.clone().multiplyScalar(sign * 0.46).addScaledVector(WORLD_UP, -0.75);
        solveTwoBoneArmIK(root, bones, side, targetPalm.sub(offset), pole);
        setBoneWorldQuat(root, hand, handOrientation);
      }
      root.updateMatrixWorld(true);
    }
  }
  return { bones, usedBinocIK };
}

/**
 * Compute world-space axis-aligned bounding box of a skinned/posed character.
 */
export function getPosedBounds(root) {
  root.updateMatrixWorld(true);
  const box = new THREE.Box3();
  const v = new THREE.Vector3();
  root.traverse((obj) => {
    if (!obj.isMesh || !obj.visible || obj.userData.isOutline || obj.name.endsWith('_outline')) {
      return;
    }
    const pos = obj.geometry?.attributes?.position;
    if (!pos) return;
    if (obj.isSkinnedMesh) {
      obj.skeleton.update();
      for (let i = 0; i < pos.count; i += 2) {
        v.fromBufferAttribute(pos, i);
        obj.applyBoneTransform(i, v);
        v.applyMatrix4(obj.matrixWorld);
        box.expandByPoint(v);
      }
    } else {
      for (let i = 0; i < pos.count; i += 2) {
        v.fromBufferAttribute(pos, i).applyMatrix4(obj.matrixWorld);
        box.expandByPoint(v);
      }
    }
  });
  return box;
}

/**
 * Compute world-space center of the character's eyes (or head-bone fallback).
 */
export function getEyeCenterWorld(root, bones) {
  const prof = root.userData.rigProfile;
  const headBone = bones.get('head');
  if (headBone) {
    headBone.updateWorldMatrix(true, false);
    const localOff = prof?.eyeLocalToHead || new THREE.Vector3(0, 0.041, 0.085);
    return headBone.localToWorld(localOff.clone());
  }
  return root.position.clone().add(new THREE.Vector3(0, 1.2, 0));
}

/**
 * Compute world-space palm center for left (`'l'`) or right (`'r'`) hand.
 */
export function getPalmWorldPos(bones, side) {
  const hand = bones.get(`hand_${side}`);
  const mid = bones.get(`middle_01_${side}`);
  const p = new THREE.Vector3();
  if (!hand) return p;
  hand.updateWorldMatrix(true, false);
  hand.getWorldPosition(p);
  if (mid) {
    const pm = new THREE.Vector3();
    mid.updateWorldMatrix(true, false);
    mid.getWorldPosition(pm);
    p.add(pm).multiplyScalar(0.5);
  }
  return p;
}

const handContactRotations = new WeakMap();

export function clearHandContacts(cast) {
  const restored = new Set();
  for (const entry of cast) {
    const rotations = handContactRotations.get(entry.charRoot);
    if (!rotations) continue;
    for (const [bone, rotation] of rotations) bone.quaternion.copy(rotation);
    entry.charRoot.updateWorldMatrix(true, true);
    handContactRotations.delete(entry.charRoot);
    restored.add(entry);
  }
  return restored;
}

export function poseHandContacts(cast, castById) {
  const changed = new Set();
  function hands(entry) {
    return ['l', 'r'].flatMap((side) => {
      if (entry.spec.hold?.both || entry.spec.hold?.[side === 'l' ? 'left' : 'right']) return [];
      const upper = entry.bones.get(`upperarm_${side}`);
      const lower = entry.bones.get(`lowerarm_${side}`);
      const wrist = entry.bones.get(`hand_${side}`);
      if (!upper || !lower || !wrist) return [];
      const shoulder = upper.getWorldPosition(new THREE.Vector3());
      const elbow = lower.getWorldPosition(new THREE.Vector3());
      const hand = wrist.getWorldPosition(new THREE.Vector3());
      return [{ entry, side, shoulder, upper, lower, wrist, length: shoulder.distanceTo(elbow) + elbow.distanceTo(hand) }];
    });
  }

  for (const entry of cast) {
    if (!entry.spec.hand_contact || changed.has(entry)) continue;
    const peer = castById.get(entry.spec.hand_contact);
    if (!peer || changed.has(peer)) continue;
    let pair;
    for (const a of hands(entry)) {
      for (const b of hands(peer)) {
        const length = a.length + b.length;
        if (length < 0.05) continue;
        for (const lower of [0.42, 0.22, 0]) {
          const target = a.shoulder.clone().lerp(b.shoulder, a.length / length);
          target.y -= Math.min(a.length, b.length) * lower;
          const extension = Math.max(a.shoulder.distanceTo(target) / a.length,
            b.shoulder.distanceTo(target) / b.length);
          const score = extension - lower * 0.28;
          if (extension > 0.94 || (pair && pair.score <= score)) continue;
          pair = { a, b, target, score };
        }
      }
    }
    if (!pair) continue;
    for (const hand of [pair.a, pair.b]) {
      const { entry: actor, side, shoulder, upper, lower, wrist } = hand;
      handContactRotations.set(actor.charRoot, [[upper, upper.quaternion.clone()], [lower, lower.quaternion.clone()]]);
      const destination = pair.target.clone().lerp(shoulder, 0.025);
      const down = new THREE.Vector3(0, -1, 0);
      for (let attempt = 0; attempt < 2; attempt++) {
        const palmOffset = getPalmWorldPos(actor.bones, side).sub(wrist.getWorldPosition(new THREE.Vector3()));
        solveTwoBoneArmIK(actor.charRoot, actor.bones, side, destination.clone().sub(palmOffset), down);
      }
      changed.add(actor);
    }
  }
  return changed;
}

// Reading poses bring both hands forward. Hold the page below the face between them.
export function storyboardGrip(handKey, poseId, propId, readableCast) {
  return readableCast && /_read$/.test(poseId) && /^prop\.(?:book|journal)/.test(propId) ? 'both' : handKey;
}

/**
 * Attach a held prop using the props manifest `grip` convention and eye-height
 * binocular alignment when applicable.
 */
export function attachPropToHand(propObj, propSpec, bones, handKey, { charRoot, usedBinocIK = false } = {}) {
  charRoot.updateMatrixWorld(true);

  // Binoculars held at eye height in a binocular pose.
  if (propSpec?.id === 'prop.binoculars' && (usedBinocIK || handKey === 'both')) {
    const palmL = getPalmWorldPos(bones, 'l');
    const palmR = getPalmWorldPos(bones, 'r');
    const palmMid = palmL.clone().add(palmR).multiplyScalar(0.5);
    const eyeC = getEyeCenterWorld(charRoot, bones);

    // Use eye-height placement if palms are near eye height; otherwise place between palms.
    const bounds = getPosedBounds(charRoot);
    const hChar = Number.isFinite(bounds.max.y) ? bounds.max.y - bounds.min.y : 1.6;
    const binocScale = hChar < 1.20 ? 0.68 : (hChar < 1.45 ? 0.76 : 0.84);
    propObj.scale.setScalar(binocScale);

    const charQuat = new THREE.Quaternion();
    charRoot.getWorldQuaternion(charQuat);
    const fwd = new THREE.Vector3(0, 0, -1).applyQuaternion(charQuat).normalize();

    const nearEyes = Math.abs(palmMid.y - eyeC.y) < 0.25;
    const worldCenter = palmMid.clone().addScaledVector(fwd, nearEyes ? 0.012 : 0.0);
    worldCenter.y += (nearEyes ? 0.008 : 0.0) - 0.0402 * binocScale;

    charRoot.add(propObj);
    propObj.position.copy(charRoot.worldToLocal(worldCenter));
    propObj.rotation.set(0, 0, 0);
    propObj.updateMatrixWorld(true);
    return;
  }

  // Two-handed non-binocular props (boxes, open journal, etc.).
  if (handKey === 'both' || propSpec?.holdable === 'two_hands') {
    const palmL = getPalmWorldPos(bones, 'l');
    const palmR = getPalmWorldPos(bones, 'r');
    const palmMid = palmL.clone().add(palmR).multiplyScalar(0.5);
    const hSize = propSpec?.size?.[1] || 0.2;

    const charQuat = new THREE.Quaternion();
    charRoot.getWorldQuaternion(charQuat);
    const span = palmR.clone().sub(palmL);
    span.y = 0;
    let xAxis;
    if (span.lengthSq() > 1e-4) {
      xAxis = span.normalize();
    } else {
      xAxis = new THREE.Vector3(1, 0, 0).applyQuaternion(charQuat).normalize();
    }
    const yAxis = new THREE.Vector3(0, 1, 0);
    const zAxis = new THREE.Vector3().crossVectors(xAxis, yAxis).normalize();
    const basis = new THREE.Matrix4().makeBasis(xAxis, yAxis, zAxis);
    const desiredWorldQuat = new THREE.Quaternion().setFromRotationMatrix(basis);

    if (propSpec?.id === 'prop.journal_open' || propSpec?.id === 'prop.book_single') {
      const tilt = new THREE.Quaternion().setFromAxisAngle(xAxis, THREE.MathUtils.degToRad(-28));
      desiredWorldQuat.premultiply(tilt);
    }

    const worldCenter = palmMid.clone();
    worldCenter.y -= hSize * 0.42;

    charRoot.add(propObj);
    propObj.position.copy(charRoot.worldToLocal(worldCenter));
    propObj.quaternion.copy(charQuat.clone().invert().multiply(desiredWorldQuat));
    propObj.updateMatrixWorld(true);
    return;
  }

  // One-hand grip attachment (`hand_r` or `hand_l`).
  const side = handKey === 'left' ? 'l' : 'r';
  const handBone = bones.get(`hand_${side}`) || bones.get('hand_r');
  if (!handBone) return;

  handBone.updateWorldMatrix(true, false);
  handBone.add(propObj);

  const midBone = bones.get(`middle_01_${side}`);
  const midLen = midBone ? midBone.position.length() : 0.095;
  const palmOffset = new THREE.Vector3(0, midLen * 0.90, 0.032 * (midLen / 0.105));

  const grip = propSpec?.grip;
  const gripSpec = grip
    ? (grip.position ? grip : (side === 'l' ? (grip.left || grip.right) : (grip.right || grip.left)))
    : null;

  if (gripSpec && Array.isArray(gripSpec.position) && Array.isArray(gripSpec.rotation_deg)) {
    let [rx, ry, rz] = gripSpec.rotation_deg;
    let [gx, gy, gz] = gripSpec.position;
    if (side === 'l' && grip?.position) {
      gx = -gx;
      ry = -ry;
      rz = -rz;
    }
    const q = new THREE.Quaternion().setFromEuler(
      new THREE.Euler(THREE.MathUtils.degToRad(rx), THREE.MathUtils.degToRad(ry), THREE.MathUtils.degToRad(rz), 'XYZ')
    );
    if (gripSpec.upright && charRoot) {
      const worldYaw = charRoot.getWorldQuaternion(new THREE.Quaternion());
      q.premultiply(handBone.getWorldQuaternion(new THREE.Quaternion()).invert().multiply(worldYaw));
    }
    const head = bones.get('head');
    const neck = bones.get('neck_01');
    if (propSpec.id === 'prop.smartphone' && head && neck && charRoot) {
      const headPosition = head.getWorldPosition(new THREE.Vector3());
      const outward = getPalmWorldPos(bones, side).sub(headPosition);
      if (outward.length() < 0.25) {
        // Use the ear and neck to orient the handset and keep its top clear of the fingers.
        const up = headPosition.clone().sub(neck.getWorldPosition(new THREE.Vector3())).normalize();
        const forward = new THREE.Vector3(0, 0, -1).applyQuaternion(charRoot.getWorldQuaternion(new THREE.Quaternion()));
        const normal = outward.normalize().addScaledVector(forward, 0.42);
        normal.addScaledVector(up, -normal.dot(up)).normalize();
        const right = up.clone().cross(normal);
        if (right.lengthSq() > 0.01) {
          const basis = new THREE.Matrix4().makeBasis(right.normalize(), up, normal);
          const rotation = new THREE.Quaternion().setFromRotationMatrix(basis);
          q.copy(handBone.getWorldQuaternion(new THREE.Quaternion()).invert().multiply(rotation));
          gy *= 0.64;
        }
      }
    }
    const gp = new THREE.Vector3(gx, gy, gz);
    propObj.quaternion.copy(q);
    propObj.position.copy(palmOffset).sub(gp.clone().applyQuaternion(q));
  } else {
    propObj.position.copy(palmOffset);
    propObj.rotation.set(0, 0, 0);
  }
  propObj.updateMatrixWorld(true);
}
