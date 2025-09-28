// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title CarbonFiMarketplace (CAFI Token Payment)
 * @notice Secure ERC-1155 marketplace using CAFI (ERC-20). Listings escrow NFTs into this contract.
 * - Listing: seller transfers NFT to contract
 * - Buying: buyer transfers CAFI to contract; contract sends NFT then distributes funds (fee + seller)
 * - Admin: set fee (bounded), set fee wallet, pause/unpause, emergency rescue for non-payment tokens
 *
 * Design goals:
 * - Checks-Effects-Interactions
 * - Use SafeERC20
 * - Minimize attack surface, clear errors, explicit invariants
 * - Compatible with OpenZeppelin v5 Ownable constructor requiring initial owner
 */

import "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "@openzeppelin/contracts/token/ERC1155/utils/ERC1155Holder.sol";

contract CarbonFiMarketplace is Ownable, ReentrancyGuard, Pausable, ERC1155Holder {
    using SafeERC20 for IERC20;

    /* ========== ERRORS ========== */
    error ZeroAddress();
    error ZeroAmount();
    error PriceZero();
    error NotApproved();
    error NotListed();
    error InsufficientListedAmount();
    error FeeTooHigh();
    error InvalidFeeWallet();
    error TransferFailed();
    error AlreadyListed();

    /* ========== IMMUTABLES & CONSTANTS ========== */
    IERC20 public immutable cafiToken; // CAFI token contract (payment token)
    IERC1155 public immutable nft;     // ERC-1155 collection

    uint256 public feeBps;                      // marketplace fee in basis points
    uint256 public constant MAX_FEE_BPS = 1000; // max 10% (1000 bps)
    address public feeWallet;                   // fee receiver

    /* ========== LISTING STORAGE ========== */
    struct Listing {
        address seller;
        uint256 tokenId;
        uint256 amount;
        uint256 pricePerItem; // in CAFI token decimals
    }

    // tokenId => seller => Listing
    mapping(uint256 => mapping(address => Listing)) private _listings;

    /* ========== EVENTS ========== */
    event ItemListed(address indexed seller, uint256 indexed tokenId, uint256 amount, uint256 pricePerItem);
    event ItemCancelled(address indexed seller, uint256 indexed tokenId, uint256 amountReturned);
    event ItemSold(address indexed seller, address indexed buyer, uint256 indexed tokenId, uint256 amount, uint256 pricePerItem);
    event FeeBpsUpdated(uint256 newFeeBps);
    event FeeWalletUpdated(address newFeeWallet);
    event EmergencyERC20Withdraw(address token, address to, uint256 amount);

    /* ========== CONSTRUCTOR ========== */
    constructor(
        address _cafiToken,
        address _nft,
        address _feeWallet,
        uint256 _feeBps,
        address _initialOwner
    ) Ownable(_initialOwner) {
        if (_cafiToken == address(0) || _nft == address(0) || _feeWallet == address(0) || _initialOwner == address(0)) revert ZeroAddress();
        if (_feeBps > MAX_FEE_BPS) revert FeeTooHigh();

        cafiToken = IERC20(_cafiToken);
        nft = IERC1155(_nft);
        feeWallet = _feeWallet;
        feeBps = _feeBps;
    }

    /* ========== VIEWS ========== */
    function getListing(uint256 tokenId, address seller) external view returns (Listing memory) {
        return _listings[tokenId][seller];
    }

    function isListed(uint256 tokenId, address seller) external view returns (bool) {
        return _listings[tokenId][seller].amount > 0;
    }

    /* ========== MAIN ACTIONS ========== */
    function listItem(uint256 tokenId, uint256 amount, uint256 pricePerItem)
        external
        whenNotPaused
        nonReentrant
    {
        if (amount == 0) revert ZeroAmount();
        if (pricePerItem == 0) revert PriceZero();
        if (nft.balanceOf(msg.sender, tokenId) < amount) revert InsufficientListedAmount();
        if (!nft.isApprovedForAll(msg.sender, address(this))) revert NotApproved();

        Listing storage existing = _listings[tokenId][msg.sender];
        if (existing.amount != 0) revert AlreadyListed();

        nft.safeTransferFrom(msg.sender, address(this), tokenId, amount, "");

        _listings[tokenId][msg.sender] = Listing({
            seller: msg.sender,
            tokenId: tokenId,
            amount: amount,
            pricePerItem: pricePerItem
        });

        emit ItemListed(msg.sender, tokenId, amount, pricePerItem);
    }

    function cancelListing(uint256 tokenId) external whenNotPaused nonReentrant {
        Listing storage listing = _listings[tokenId][msg.sender];
        uint256 amt = listing.amount;
        if (amt == 0) revert NotListed();

        delete _listings[tokenId][msg.sender];
        nft.safeTransferFrom(address(this), msg.sender, tokenId, amt, "");

        emit ItemCancelled(msg.sender, tokenId, amt);
    }

    function buyItem(address seller, uint256 tokenId, uint256 amount)
        external
        whenNotPaused
        nonReentrant
    {
        if (seller == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();

        Listing storage listing = _listings[tokenId][seller];
        uint256 listedAmount = listing.amount;
        if (listedAmount < amount) revert InsufficientListedAmount();

        uint256 pricePerItem = listing.pricePerItem;
        uint256 totalPrice = pricePerItem * amount;
        if (pricePerItem != 0 && totalPrice / pricePerItem != amount) revert PriceZero();

        uint256 feeAmount = (totalPrice * feeBps) / 10000;
        uint256 sellerAmount = totalPrice - feeAmount;

        cafiToken.safeTransferFrom(msg.sender, address(this), totalPrice);

        listing.amount = listedAmount - amount;
        if (listing.amount == 0) {
            delete _listings[tokenId][seller];
        }

        nft.safeTransferFrom(address(this), msg.sender, tokenId, amount, "");

        if (feeAmount > 0) {
            cafiToken.safeTransfer(feeWallet, feeAmount);
        }
        if (sellerAmount > 0) {
            cafiToken.safeTransfer(seller, sellerAmount);
        }

        emit ItemSold(seller, msg.sender, tokenId, amount, pricePerItem);
    }

    /* ========== ADMIN ========== */
    function setFeeBps(uint256 _feeBps) external onlyOwner {
        if (_feeBps > MAX_FEE_BPS) revert FeeTooHigh();
        feeBps = _feeBps;
        emit FeeBpsUpdated(_feeBps);
    }

    function setFeeWallet(address _feeWallet) external onlyOwner {
        if (_feeWallet == address(0)) revert InvalidFeeWallet();
        feeWallet = _feeWallet;
        emit FeeWalletUpdated(_feeWallet);
    }

    function pauseMarketplace() external onlyOwner {
        _pause();
    }

    function unpauseMarketplace() external onlyOwner {
        _unpause();
    }

    function emergencyWithdrawERC20(address tokenAddress, address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();

        IERC20(tokenAddress).safeTransfer(to, amount);
        emit EmergencyERC20Withdraw(tokenAddress, to, amount);
    }

    /* ========== INTERFACE SUPPORT ========== */
    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC1155Holder) returns (bool) {
        return super.supportsInterface(interfaceId);
    }
}
