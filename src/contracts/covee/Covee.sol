/*
    This file is part of the Covee Network protocol (smart contracts).

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU Affero General Public License as published by
    the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.

    This program is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU Affero General Public License for more details.

    You should have received a copy of the GNU Affero General Public License
    along with this program.  If not, see <http://www.gnu.org/licenses/>.
*/

/**
 * @title Covee Contract
 * @version 0.7
 * @author Validity Labs AG <info@validitylabs.org>
 * @author Covee Network AG <info@covee.network>
 * @dev The Covee contract contains functionality which requires consensus, and therefore is justified to put into a smart contract.
 **/
// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.20;

import "../token/CoveeToken.sol";
import "./CoveeSingleTxInterface.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

contract Covee is ICoveeSingleTxInterface, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 constant INITIATOR_ROLE = 0;
    uint256 constant ONE_COVEE_TOKEN = 1e18;

    struct Project {
        uint256 applicationDeadline;
        uint256 teamFormationDeadline;
        uint256 projectStartTime;
        address initiator;
    }

    enum Stages {
        ProjectApplicationTime,
        ProjectMemberSelection,
        ProjectDefinition,
        ProjectInProgress,
        ProjectInvalid,
        ProjectEnded
    }

    IERC20 public coveeToken;
    address public contractTrustee;
    address public contractFeeBeneficiary;
    uint256 public contractTxFeeDefault;

    mapping(bytes32 => Project) public project;
    mapping(bytes32 => Stages) public stage;
    mapping(bytes32 => bool) public applicant;
    mapping(bytes32 => address[]) public projectMembers;
    mapping(bytes32 => uint256[]) public projectStakingAmounts;
    mapping(bytes32 => bool[]) public projectRoleHasApplication;
    mapping(bytes32 => uint256) public projectRoleNumberOfApplication;
    mapping(bytes32 => uint256) public projectTotalStake;
    mapping(bytes32 => uint256[]) public projectMilestoneDeadlines;
    mapping(bytes32 => uint256[]) public projectInitiatorReviewDeadlines;
    mapping(bytes32 => uint256[]) public projectPeerReviewDeadlines;
    mapping(bytes32 => uint256) public projectReward;
    mapping(bytes32 => uint256) public projectRewardRemainder;
    mapping(bytes32 => uint256[]) public projectMilestoneExpectedProgress;
    mapping(bytes32 => uint256[]) public projectMilestoneRealizedProgress;
    mapping(bytes32 => uint256[]) public projectMilestoneSplitOfContributions;
    mapping(bytes32 => bool) public projectMemberPaid;
    mapping(bytes32 => uint256) public projectTxFee;
    mapping(bytes32 => bool) public projectTxFeePaid;

    constructor(
        address _coveeToken,
        address _contractTrustee,
        address _contractFeeBeneficiary
    ) {
        require(address(0) != address(_coveeToken));
        coveeToken = IERC20(_coveeToken);
        contractTrustee = _contractTrustee;
        contractFeeBeneficiary = _contractFeeBeneficiary;
        contractTxFeeDefault = 1e16; // our default is a 1% fee
    }

    modifier atStage(Stages _stage, bytes32 _projectId) {
        require(stage[_projectId] == _stage, "Covee: not at required stage");
        _;
    }

    modifier guardStages(bytes32 _projectId) {
        if (
            stage[_projectId] == Stages.ProjectApplicationTime &&
            block.timestamp >= project[_projectId].applicationDeadline
        ) {
            if (projectRoleNumberOfApplication[_projectId] == projectMembers[_projectId].length) {
                stage[_projectId] = Stages.ProjectMemberSelection;
                emit StageTransited(_projectId, Stages.ProjectApplicationTime, Stages.ProjectMemberSelection);
            } else {
                stage[_projectId] = Stages.ProjectInvalid;
                emit StageTransited(_projectId, Stages.ProjectApplicationTime, Stages.ProjectInvalid);
            }
        } else if (
            stage[_projectId] == Stages.ProjectMemberSelection &&
            block.timestamp >= project[_projectId].teamFormationDeadline
        ) {
            stage[_projectId] = Stages.ProjectInvalid;
            emit StageTransited(_projectId, Stages.ProjectMemberSelection, Stages.ProjectInvalid);
        } else if (
            stage[_projectId] == Stages.ProjectInProgress &&
            block.timestamp >=
            projectPeerReviewDeadlines[_projectId][projectMilestoneDeadlines[_projectId].length - 1]
        ) {
            stage[_projectId] = Stages.ProjectEnded;
            emit StageTransited(_projectId, Stages.ProjectInProgress, Stages.ProjectEnded);
        }
        _;
    }

    event StageTransited(bytes32 indexed _projectId, Stages oldState, Stages newState);

    function setContractTxFeeDefault(uint256 _contractTxFeeDefault) external {
        require(msg.sender == contractTrustee, "Covee: only trustee can call this");
        require(ONE_COVEE_TOKEN > _contractTxFeeDefault, "Covee: fee must be less than 100%");
        contractTxFeeDefault = _contractTxFeeDefault;
    }

    function getCurrentStage(bytes32 _projectId)
        external
        guardStages(_projectId)
        returns (uint256 result)
    {
        return uint256(stage[_projectId]);
    }

    function startApplicationPeriod(
        bytes32 _projectId,
        uint256 _roleCount,
        uint256 _applicationDeadline,
        uint256 _teamFormationDeadline,
        uint256 _projectStartTime,
        uint256[] memory _projectStakingAmounts,
        uint256 _projectReward,
        address _sender
    ) public override atStage(Stages.ProjectApplicationTime, _projectId) {
        require(msg.sender == address(coveeToken), "Covee: caller must be the token contract");
        require(project[_projectId].initiator == address(0), "Covee: project already exists");
        require(0 < _roleCount && _roleCount < 42, "Covee: invalid role count");
        require(_projectStartTime > block.timestamp, "Covee: project start time in the past");
        require(_roleCount == _projectStakingAmounts.length, "Covee: role count and staking amounts mismatch");
        require(_applicationDeadline < _teamFormationDeadline, "Covee: application deadline must be before team formation deadline");
        require(_teamFormationDeadline < _projectStartTime, "Covee: team formation deadline must be before project start time");

        projectStakingAmounts[_projectId] = _projectStakingAmounts;
        projectMembers[_projectId] = new address[](_roleCount);

        projectReward[_projectId] = _projectReward;
        projectRewardRemainder[_projectId] = _projectReward;

        project[_projectId].applicationDeadline = _applicationDeadline;
        project[_projectId].teamFormationDeadline = _teamFormationDeadline;
        project[_projectId].initiator = _sender;
        project[_projectId].projectStartTime = _projectStartTime;

        projectRoleHasApplication[_projectId] = new bool[](_roleCount);
        projectTxFee[_projectId] = contractTxFeeDefault;

        uint256 sum = 0;
        for (uint256 i = 0; i < _projectStakingAmounts.length; i = i + 1) {
            sum = sum + _projectStakingAmounts[i];
        }
        projectTotalStake[_projectId] = sum;

        applyForRole(_projectId, INITIATOR_ROLE, _projectStakingAmounts[INITIATOR_ROLE], _sender);
    }

    function applyForRole(
        bytes32 _projectId,
        uint256 _roleIndex,
        uint256 _amount,
        address _sender
    ) public override guardStages(_projectId) atStage(Stages.ProjectApplicationTime, _projectId) {
        require(msg.sender == address(coveeToken), "Covee: caller must be the token contract");
        if (INITIATOR_ROLE == _roleIndex) {
            require(project[_projectId].initiator == _sender, "Covee: only initiator can apply for initiator role");
        }

        require(projectStakingAmounts[_projectId][_roleIndex] == _amount, "Covee: incorrect staking amount");
        bytes32 projectRoleId = composeBytes32Uint256Key(_projectId, _roleIndex);
        bytes32 applicantForRoleId = composeBytes32AddressKey(projectRoleId, _sender);
        require(!applicant[applicantForRoleId], "Covee: applicant already applied");
        if (!projectRoleHasApplication[_projectId][_roleIndex]) {
            projectRoleNumberOfApplication[_projectId] = projectRoleNumberOfApplication[_projectId] + 1;
            projectRoleHasApplication[_projectId][_roleIndex] = true;
        }
        applicant[applicantForRoleId] = true;
    }

    function claimMoneyBack(bytes32 _projectId, uint256 _roleIndex) external nonReentrant guardStages(_projectId) {
        require(
            stage[_projectId] == Stages.ProjectInProgress ||
                stage[_projectId] == Stages.ProjectInvalid ||
                stage[_projectId] == Stages.ProjectDefinition ||
                stage[_projectId] == Stages.ProjectEnded,
            "Covee: cannot claim money back at this stage"
        );

        bytes32 applicantForRoleId = composeBytes32Uint256AddressKey(_projectId, _roleIndex, msg.sender);

        if (stage[_projectId] != Stages.ProjectInvalid) {
            require(!isTeamMember(_projectId, _roleIndex, msg.sender), "Covee: team members cannot claim money back");
        }

        require(applicant[applicantForRoleId], "Covee: not an applicant");
        applicant[applicantForRoleId] = false;
        uint256 reimbursement = projectStakingAmounts[_projectId][_roleIndex];
        coveeToken.safeApprove(msg.sender, reimbursement);
        emit Reimbursed(_projectId, msg.sender, reimbursement);
    }

    event Reimbursed(bytes32 indexed projectId, address beneficiary, uint256 amount);

    function confirmTeamMembers(bytes32 _projectId, address[] memory _winners)
        external
        guardStages(_projectId)
        atStage(Stages.ProjectMemberSelection, _projectId)
    {
        require(block.timestamp >= project[_projectId].applicationDeadline, "Covee: application period not over yet");
        require(msg.sender == project[_projectId].initiator, "Covee: only initiator can confirm team members");
        require(_winners.length == projectMembers[_projectId].length, "Covee: incorrect number of winners");
        projectMembers[_projectId] = _winners;
        stage[_projectId] = Stages.ProjectDefinition;
        emit projectMembersConfirmed(_projectId);
    }

    event projectMembersConfirmed(bytes32 indexed projectId);

    function cancelTeamFormation(bytes32 _projectId)
        external
        guardStages(_projectId)
        atStage(Stages.ProjectMemberSelection, _projectId)
    {
        require(msg.sender == project[_projectId].initiator, "Covee: only initiator can cancel");
        stage[_projectId] = Stages.ProjectInvalid;
    }

    function defineProject(
        bytes32 _projectId,
        uint256[] memory _projectMilestoneDeadlines,
        uint256[] memory _projectInitiatorReviewDeadlines,
        uint256[] memory _projectPeerReviewDeadlines,
        uint256[] memory _projectMilestoneExpectedProgress
    ) external guardStages(_projectId) atStage(Stages.ProjectDefinition, _projectId) {
        require(msg.sender == project[_projectId].initiator, "Covee: only initiator can define project");
        require(block.timestamp >= project[_projectId].teamFormationDeadline, "Covee: team formation period not over yet");
        require(
            _projectMilestoneDeadlines.length == _projectInitiatorReviewDeadlines.length,
            "number of _projectInitiatorReviewDeadlines inconsistent"
        );
        require(
            _projectMilestoneDeadlines.length == _projectPeerReviewDeadlines.length,
            "number of _projectPeerReviewDeadlines inconsistent"
        );
        require(
            _projectMilestoneDeadlines.length == _projectMilestoneExpectedProgress.length,
            "number of _projectMilestoneExpectedProgress inconsistent"
        );
        require(sumEqualsOne(_projectMilestoneExpectedProgress), "the _projectMilestoneExpectedProgress must sum to 100%");
        projectMilestoneRealizedProgress[_projectId] = new uint256[](_projectMilestoneDeadlines.length);
        projectMilestoneDeadlines[_projectId] = _projectMilestoneDeadlines;
        projectInitiatorReviewDeadlines[_projectId] = _projectInitiatorReviewDeadlines;
        projectPeerReviewDeadlines[_projectId] = _projectPeerReviewDeadlines;
        projectMilestoneExpectedProgress[_projectId] = _projectMilestoneExpectedProgress;
        stage[_projectId] = Stages.ProjectInProgress;
        emit ProjectDefined(_projectId);
    }

    event ProjectDefined(bytes32 indexed _projectId);

    function sumEqualsOne(uint256[] memory _array) private pure returns (bool) {
        require(_array.length < 100, "Covee: array too long");
        uint256 sum;
        for (uint256 i = 0; i < _array.length; i = i + 1) {
            sum = sum + _array[i];
        }
        require(sum <= ONE_COVEE_TOKEN, "sum over array is larger than 1");
        return sum == ONE_COVEE_TOKEN;
    }

    function reviewAsInitiator(
        bytes32 _projectId,
        uint256 _milestoneId,
        uint256 _realizeProgress
    ) external atStage(Stages.ProjectInProgress, _projectId) {
        require(msg.sender == project[_projectId].initiator, "Covee: only initiator can review");
        require(_milestoneId < projectMilestoneDeadlines[_projectId].length, "Covee: invalid milestone id");
        require(block.timestamp >= projectMilestoneDeadlines[_projectId][_milestoneId], "Covee: milestone not yet ended");
        require(block.timestamp < projectInitiatorReviewDeadlines[_projectId][_milestoneId], "Covee: initiator review period over");
        projectMilestoneRealizedProgress[_projectId][_milestoneId] = _realizeProgress;

        sumEqualsOne(projectMilestoneRealizedProgress[_projectId]);
        emit InitiatorReviewedMilestone(_projectId, _milestoneId);
    }

    event InitiatorReviewedMilestone(bytes32 indexed projectId, uint256 milestone);

    function submitSplitOfContributions(
        bytes32 _projectId,
        uint256 _milestoneId,
        uint256[] memory _split
    ) external nonReentrant {
        require(msg.sender == contractTrustee, "Covee: only trustee can submit split");
        require(_milestoneId < projectMilestoneDeadlines[_projectId].length, "Covee: invalid milestone id");
        require(block.timestamp >= projectInitiatorReviewDeadlines[_projectId][_milestoneId], "Covee: initiator review period not over");
        require(block.timestamp < projectPeerReviewDeadlines[_projectId][_milestoneId], "Covee: peer review period over");
        require(sumEqualsOne(_split), "Covee: split must sum to 100%");

        if (projectMilestoneRealizedProgress[_projectId][_milestoneId] == 0) {
            projectMilestoneRealizedProgress[_projectId][_milestoneId] = projectMilestoneExpectedProgress[_projectId][
                _milestoneId
            ];
        }

        allocateSplitOfContributions(_projectId, _milestoneId, _split);
        bytes32 projectMilestoneId = composeBytes32Uint256Key(_projectId, _milestoneId);
        projectMilestoneSplitOfContributions[projectMilestoneId] = _split;
        emit ProjectMilestonePaymentProcessed(_projectId, _milestoneId);
    }

    event ProjectMilestonePaymentProcessed(bytes32 indexed projectId, uint256 milestone);

    function allocateSplitOfContributions(
        bytes32 _projectId,
        uint256 _milestoneId,
        uint256[] memory _split
    ) internal {
        uint256 feePercentage = projectTxFee[_projectId];
        uint256 reward = projectReward[_projectId];
        uint256 contribution = calculateMilestoneProgress(_projectId, _milestoneId);
        uint256 txFee = (feePercentage * reward * contribution) / (ONE_COVEE_TOKEN**2);

        projectRewardRemainder[_projectId] = projectRewardRemainder[_projectId] - txFee;
        coveeToken.safeApprove(contractFeeBeneficiary, txFee);

        uint256 constDividend = ((ONE_COVEE_TOKEN - feePercentage) * reward * contribution) / (ONE_COVEE_TOKEN**2);
        uint256 payoutClientFee;
        for (uint256 i = 0; i < _split.length; i = i + 1) {
            payoutClientFee = (constDividend * _split[i]) / ONE_COVEE_TOKEN;
            projectRewardRemainder[_projectId] = projectRewardRemainder[_projectId] - payoutClientFee;
            coveeToken.safeApprove(projectMembers[_projectId][i], payoutClientFee);
        }
        emit ProjectMilestonePaymentsApproved(_projectId, _milestoneId);
    }

    event ProjectMilestonePaymentsApproved(bytes32 indexed _projectId, uint256 indexed _milestoneId);

    function calculateMilestoneProgress(bytes32 _projectId, uint256 _milestoneId)
        private
        view
        returns (uint256)
    {
        return
            _milestoneId > 0
                ? (projectMilestoneRealizedProgress[_projectId][_milestoneId] -
                    projectMilestoneRealizedProgress[_projectId][_milestoneId - 1])
                : projectMilestoneRealizedProgress[_projectId][_milestoneId];
    }

    function payoutCoveeFee(bytes32 _projectId)
        external
        nonReentrant
        guardStages(_projectId)
        atStage(Stages.ProjectEnded, _projectId)
    {
        require(!projectTxFeePaid[_projectId], "Covee: fee already paid");
        projectTxFeePaid[_projectId] = true;

        uint256 txFee = (projectTxFee[_projectId] * projectTotalStake[_projectId]) / ONE_COVEE_TOKEN;
        coveeToken.safeApprove(contractFeeBeneficiary, txFee);
        emit CoveeFeePaidOut(_projectId);
    }

    event CoveeFeePaidOut(bytes32 indexed _projectId);

    function payoutStakedTokens(bytes32 _projectId, uint256 _roleIndex)
        external
        nonReentrant
        guardStages(_projectId)
        atStage(Stages.ProjectEnded, _projectId)
    {
        require(isTeamMember(_projectId, _roleIndex, msg.sender), "Covee: not a team member");
        bytes32 applicantForRoleId = composeBytes32Uint256AddressKey(_projectId, _roleIndex, msg.sender);
        require(!projectMemberPaid[applicantForRoleId], "Covee: member already paid");

        // Note: The order of operations is important here to avoid precision loss.
        // We multiply before dividing to keep the precision.
        uint256 withoutTransactionFeeDivided = ((ONE_COVEE_TOKEN - projectTxFee[_projectId]) *
            projectTotalStake[_projectId]) / ONE_COVEE_TOKEN;

        bytes32 projectMilestoneId;
        uint256 sum = 0;
        for (uint256 x = 0; x < projectMilestoneDeadlines[_projectId].length; x = x + 1) {
            projectMilestoneId = composeBytes32Uint256Key(_projectId, x);
            require(projectMilestoneSplitOfContributions[projectMilestoneId].length > 0, "Covee: split not submitted");
            sum =
                sum +
                ((calculateMilestoneProgress(_projectId, x) *
                    projectMilestoneSplitOfContributions[projectMilestoneId][_roleIndex])) /
                projectMilestoneRealizedProgress[_projectId][projectMilestoneDeadlines[_projectId].length - 1];
        }
        projectMemberPaid[applicantForRoleId] = true;

        coveeToken.safeApprove(msg.sender, (withoutTransactionFeeDivided * sum) / ONE_COVEE_TOKEN);
        emit StakePaidOut(_projectId, _roleIndex);
    }

    event StakePaidOut(bytes32 indexed _projectId, uint256 indexed _roleId);

    function reimburseInitiator(bytes32 _projectId) external nonReentrant guardStages(_projectId) {
        require(msg.sender == project[_projectId].initiator, "Covee: only initiator can reimburse");
        require(
            stage[_projectId] == Stages.ProjectEnded || stage[_projectId] == Stages.ProjectInvalid,
            "Covee: cannot reimburse at this stage"
        );
        uint256 remainder = projectRewardRemainder[_projectId];
        projectRewardRemainder[_projectId] = 0;
        coveeToken.safeApprove(msg.sender, remainder);
        emit InitiatorReimbursed(_projectId);
    }

    event InitiatorReimbursed(bytes32 indexed _projectId);

    function composeBytes32Uint256Key(bytes32 _primaryKey, uint256 _secondaryKey)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encodePacked(_primaryKey, _secondaryKey));
    }

    function composeBytes32Uint256AddressKey(
        bytes32 _projectId,
        uint256 _roleId,
        address _applicant
    ) public pure returns (bytes32) {
        bytes32 projectRoleId = composeBytes32Uint256Key(_projectId, _roleId);
        bytes32 applicantForRoleId = keccak256(abi.encodePacked(projectRoleId, _applicant));
        return applicantForRoleId;
    }

    function composeBytes32AddressKey(bytes32 _primaryKey, address _secondaryKey)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encodePacked(_primaryKey, _secondaryKey));
    }

    function isTeamMember(
        bytes32 _projectId,
        uint256 _roleId,
        address _applicant
    ) private view returns (bool) {
        return projectMembers[_projectId][_roleId] == _applicant;
    }
}
