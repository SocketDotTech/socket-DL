// SPDX-License-Identifier: GPL-3.0-only
pragma solidity 0.8.19;

import "../Setup.t.sol";
import "../../contracts/socket/SocketBatcher.sol";
import "../../contracts/examples/Counter.sol";

contract SocketBatcherTest is Setup {
    Counter srcCounter__;
    Counter dstCounter__;
    SocketBatcher batcher__;

    uint256 addAmount = 100;
    uint256 subAmount = 40;
    bool isFast = true;
    uint256 index = isFast ? 0 : 1;

    bytes32[] roots;

    event ExecutionSuccess(bytes32 msgId);
    event ExecutionFailed(bytes32 msgId, string result);
    event ExecutionFailedBytes(bytes32 msgId, bytes result);
    event PacketVerifiedAndSealed(
        address indexed transmitter,
        bytes32 indexed packetId,
        bytes32 root,
        bytes signature
    );

    function setUp() external {
        uint256[] memory transmitterPrivateKeys = new uint256[](1);
        transmitterPrivateKeys[0] = _transmitterPrivateKey;

        _dualChainSetup(transmitterPrivateKeys);
        _deployPlugContracts();

        _configPlugContracts(index);
        batcher__ = new SocketBatcher(address(this));
    }

    function _deployPlugContracts() internal {
        vm.startPrank(_plugOwner);

        // deploy counters
        srcCounter__ = new Counter(address(_a.socket__));
        dstCounter__ = new Counter(address(_b.socket__));

        vm.stopPrank();
    }

    function _configPlugContracts(uint256 socketConfigIndex) internal {
        hoax(_plugOwner);
        srcCounter__.setSocketConfig(
            _b.chainSlug,
            address(dstCounter__),
            address(_a.configs__[socketConfigIndex].switchboard__)
        );

        hoax(_plugOwner);
        dstCounter__.setSocketConfig(
            _a.chainSlug,
            address(srcCounter__),
            address(_b.configs__[socketConfigIndex].switchboard__)
        );
    }

    /**
     * @notice Regression test for #437: one failing destination plug must not
     * revert the whole batch. The good message executes, the failing one is
     * recorded via ExecutionFailedBytes, and neither is rolled back.
     */
    function testExecuteBatchContinuesAfterFailingPlug() external {
        uint256 amount = 100;
        bytes memory addPayload = abi.encode(
            keccak256("OP_ADD"),
            amount,
            _plugOwner
        );
        bytes memory subPayload = abi.encode(
            keccak256("OP_SUB"),
            150,
            _plugOwner
        );
        bytes memory proof = abi.encode(0);
        address capacitor = address(_a.configs__[index].capacitor__);

        // sub amount (150) exceeds the counter after the add (100), so the
        // destination plug reverts on the second message
        uint256 executionFee = _sendAddAndSub(amount, 150);

        bytes32 msgIdGood = _packMessageId(
            _a.chainSlug,
            address(dstCounter__),
            0
        );
        bytes32 msgIdBad = _packMessageId(
            _a.chainSlug,
            address(dstCounter__),
            1
        );

        (bytes32 packetIdGood, bytes32 rootGood) = sealAndPropose(
            capacitor,
            DEFAULT_BATCH_LENGTH
        );
        (bytes32 packetIdBad, bytes32 rootBad) = sealAndPropose(
            capacitor,
            DEFAULT_BATCH_LENGTH
        );
        _attestOnDst(
            address(_b.configs__[index].switchboard__),
            _b.chainSlug,
            packetIdGood,
            0,
            rootGood,
            _watcherPrivateKey
        );
        _attestOnDst(
            address(_b.configs__[index].switchboard__),
            _b.chainSlug,
            packetIdBad,
            0,
            rootBad,
            _watcherPrivateKey
        );

        SocketBatcher.ExecuteRequest[]
            memory requests = new SocketBatcher.ExecuteRequest[](2);
        requests[0] = _buildRequest(
            packetIdGood,
            rootGood,
            msgIdGood,
            addPayload,
            executionFee,
            proof
        );
        requests[1] = _buildRequest(
            packetIdBad,
            rootBad,
            msgIdBad,
            subPayload,
            executionFee,
            proof
        );

        // good message succeeds, failing one is recorded — in that order
        vm.recordLogs();
        batcher__.executeBatch(address(_b.socket__), requests);
        _assertBatchEvents(msgIdGood, msgIdBad);

        // good message executed, bad one consumed without rolling it back
        assertEq(dstCounter__.counter(), amount);
        assertTrue(_b.socket__.messageExecuted(msgIdGood));
        assertTrue(_b.socket__.messageExecuted(msgIdBad));

        // retry of the failed message is blocked by the replay guard
        vm.expectRevert(SocketDst.MessageAlreadyExecuted.selector);
        _executePayloadOnDst(
            _b,
            ExecutePayloadOnDstParams(
                packetIdBad,
                0,
                msgIdBad,
                _minMsgGasLimit,
                bytes32(0),
                executionFee,
                rootBad,
                subPayload,
                proof
            )
        );
    }

    function _assertBatchEvents(
        bytes32 msgIdGood_,
        bytes32 msgIdBad_
    ) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 successTopic = keccak256("ExecutionSuccess(bytes32)");
        bytes32 failedTopic = keccak256(
            "ExecutionFailedBytes(bytes32,bytes)"
        );

        bool sawSuccess;
        bool sawFailure;
        uint256 successIndex;
        uint256 failureIndex;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == successTopic) {
                (bytes32 loggedMsgId) = abi.decode(logs[i].data, (bytes32));
                if (loggedMsgId == msgIdGood_) {
                    sawSuccess = true;
                    successIndex = i;
                }
            }
            if (logs[i].topics[0] == failedTopic) {
                (bytes32 loggedMsgId, bytes memory reason) = abi.decode(
                    logs[i].data,
                    (bytes32, bytes)
                );
                if (
                    loggedMsgId == msgIdBad_ &&
                    keccak256(reason) ==
                    keccak256(
                        abi.encodeWithSelector(
                            Counter.InvalidAmount.selector
                        )
                    )
                ) {
                    sawFailure = true;
                    failureIndex = i;
                }
            }
        }

        assertTrue(sawSuccess);
        assertTrue(sawFailure);
        assertLt(successIndex, failureIndex);
    }

    function _sendAddAndSub(
        uint256 addAmount_,
        uint256 subAmount_
    ) internal returns (uint256 executionFee_) {
        (uint256 switchboardFees, uint256 verificationFee) = _a
            .configs__[index]
            .switchboard__
            .getMinFees(_b.chainSlug);

        uint256 socketFees;
        (executionFee_, socketFees) = _a
            .executionManager__
            .getExecutionTransmissionMinFees(
                _minMsgGasLimit,
                100,
                bytes32(0),
                _transmissionParams,
                _b.chainSlug,
                address(_a.transmitManager__)
            );

        uint256 value = switchboardFees +
            socketFees +
            verificationFee +
            executionFee_;

        // executionFees to be recomputed which is totalValue - (socketFees + switchboardFees)
        // verificationOverheadFees also should go to Executor, hence we do the additional computation below
        executionFee_ = verificationFee + executionFee_;

        hoax(_plugOwner);
        srcCounter__.remoteAddOperation{value: value}(
            _b.chainSlug,
            addAmount_,
            _minMsgGasLimit,
            bytes32(0),
            bytes32(0)
        );

        hoax(_plugOwner);
        srcCounter__.remoteSubOperation{value: value}(
            _b.chainSlug,
            subAmount_,
            _minMsgGasLimit,
            bytes32(0),
            bytes32(0)
        );
    }

    function _buildRequest(
        bytes32 packetId_,
        bytes32 root_,
        bytes32 msgId_,
        bytes memory payload_,
        uint256 executionFee_,
        bytes memory proof_
    ) internal view returns (SocketBatcher.ExecuteRequest memory) {
        return
            SocketBatcher.ExecuteRequest(
                ISocket.ExecutionDetails(
                    packetId_,
                    0,
                    _minMsgGasLimit,
                    proof_,
                    _createSignature(root_, _executorPrivateKey)
                ),
                ISocket.MessageDetails(
                    msgId_,
                    executionFee_,
                    _minMsgGasLimit,
                    bytes32(0),
                    payload_
                )
            );
    }
}
