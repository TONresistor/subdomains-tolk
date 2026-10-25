import "@acton/build"
import "@acton/emulation/config"
import "@acton/emulation/network"
import "@acton/emulation/testing"
import "@acton/testing/expect"
import "@acton/types/message"
import "@acton/types/transaction"
import "@contracts/dns-utils"
import "@contracts/errors"
import "@contracts/messages"
import "@contracts/metadata"
import "@contracts/storage"
import "@wrappers/SubdomainCollection.gen"
import "test-utils"

fun budgetLabel(length: int): slice {
    var b = beginCell().storeUint(97, 8);
    repeat (length - 2) {
        b.storeUint(45, 8);
    }
    return b.storeUint(97, 8).endCell().beginParse();
}

fun maxCellsContent(): cell {
    var tail = beginCell().storeUint(0, 256).storeUint(0, 256).endCell();
    var i = 1;
    repeat (29) {
        var node = beginCell().storeUint(i, 16).storeUint(0, 256);
        if (i == 29) {
            node.storeUint(0, 256).storeUint(0, 256).storeUint(0, 239);
        } else {
            node.storeUint(0, 240);
        }
        tail = node.storeRef(tail).endCell();
        i += 1;
    }
    var fields: map<uint256, cell> = [];
    fields.set("name".sha256(), tail);
    val content = beginCell().storeUint(0, 8).storeDict(fields.toLowLevelDict()).endCell();
    val (cells, bits, _, complete) = content.calculateSize(MAX_METADATA_CELLS);
    expect(complete).toEqual(true);
    expect(cells).toEqual(MAX_METADATA_CELLS);
    expect(bits! <= MAX_METADATA_BITS).toEqual(true);
    assertOnchainMetadata(content);
    return content;
}

fun seededBudgetCollection(count: int, linked: bool): (SubdomainCollection, Treasury, Treasury) {
    val master = newActor("budget-master");
    val parent = newActor("budget-parent");
    val admin = newActor("budget-admin");
    val user = newActor("budget-user");
    var minted: map<uint256, ()> = [];
    var i = 0;
    repeat (count) {
        val label = beginCell()
            .storeSlice(labelSlice("fill"))
            .storeUint(97 + i / 676, 8)
            .storeUint(97 + (i / 26) % 26, 8)
            .storeUint(97 + i % 26, 8)
            .endCell()
            .beginParse();
        minted.set(label.hash(), ());
        i += 1;
    }
    val state: CollectionStorage = {
        master: master.address,
        parentDomain: parent.address,
        admin: admin.address,
        origin: CollectionOrigin {
            linkedAdmin: linked ? admin.address : master.address,
            isLinkedAtDeployment: linked,
            lastFactoryHandoff: null,
        }.toCell(),
        isLinked: linked,
        lastParentFillUp: blockchain.now(),
        meta: makeMeta().toCell(),
        names: CollectionNames {
            reserved: [],
            minted,
            mintedCount: count,
        }.toCell(),
        policy: CollectionPolicyState {
            accessMode: ACCESS_PUBLIC,
            withdrawableRevenue: 0,
            allowlist: [],
            pendingMints: [],
            parentGeneration: 0,
            pendingParentReturn: null,
        }.toCell(),
    };
    val stateInit: ContractState = { code: build("SubdomainCollection"), data: state.toCell() };
    val coll = SubdomainCollection {
        address: AutoDeployAddress { stateInit }.calculateAddress(),
        stateInit,
    };
    coll.deploy(master.address, { value: grams("1"), bounce: false });
    expect(coll.getMintedCount()).toEqual(count);
    return (coll, parent, user);
}

get fun `test mint budget: all label lengths use 0.1 and reject one nanogram less`() {
    testing.setNow(1700000000);
    val (coll, _parent, _admin, user) = deployLockedCollection();
    val q64 = coll.getMintQuote(user.address, 64);
    val q65 = coll.getMintQuote(user.address, 65);
    expect(q64.requiredValue - q64.effectivePrice).toEqual(grams("0.1"));
    expect(q65.requiredValue - q65.effectivePrice).toEqual(grams("0.1"));
    val legacy = coll.sendRegisterSubdomain(
        user.address,
        1,
        budgetLabel(65),
        true,
        testOnchainMetadata(),
        { value: q65.effectivePrice + grams("0.07"), bounce: true },
    );
    expect(legacy).toHaveFailedTx({ to: coll.address, exitCode: ERROR_INSUFFICIENT_MINT_VALUE });
    val short = coll.sendRegisterSubdomain(
        user.address,
        2,
        budgetLabel(65),
        true,
        testOnchainMetadata(),
        { value: q65.requiredValue - 1, bounce: true },
    );
    expect(short).toHaveFailedTx({ to: coll.address, exitCode: ERROR_INSUFFICIENT_MINT_VALUE });
    expect(coll.getMintedCount()).toEqual(0);
    expect(coll.getIsMintPending(budgetLabel(65).hash())).toEqual(false);
    val a = coll.sendRegisterSubdomain(
        user.address,
        3,
        budgetLabel(64),
        true,
        testOnchainMetadata(),
        { value: q64.requiredValue, bounce: true },
    );
    expect(a).toHaveSuccessfulTx({ to: coll.address });
    val b = coll.sendRegisterSubdomain(
        user.address,
        4,
        budgetLabel(65),
        true,
        testOnchainMetadata(),
        { value: q65.requiredValue, bounce: true },
    );
    expect(b).toHaveSuccessfulTx({ to: coll.address });
    expect(mintExcesses(a, coll.address, user.address, 3)).toBeGreater(grams("0.02"));
    expect(mintExcesses(b, coll.address, user.address, 4)).toBeGreater(grams("0.02"));
    expect(coll.getWithdrawableRevenue()).toEqual(q64.effectivePrice + q65.effectivePrice);
}

fun stressBudget(count: int, linked: bool, due: bool) {
    testing.setNow(1700000000);
    val (coll, parent, user) = seededBudgetCollection(count, linked);
    if (due) {
        testing.setNow(1700000000 + PARENT_HEARTBEAT_INTERVAL + 1);
    }
    val content = maxCellsContent();
    val lengths: array<int> = due ? [126, 64, 65] : [64, 65, 126];
    var i = 0;
    repeat (3) {
        val length = lengths.get(i);
        val quote = coll.getMintQuote(user.address, length);
        val base = grams("0.1");
        val heartbeat = !linked && due && i == 0;
        expect(quote.requiredValue - quote.effectivePrice).toEqual(
            base + (heartbeat ? PARENT_HEARTBEAT_AMOUNT : 0 as coins),
        );
        val before = testing.getAccountBalance(coll.address);
        val surplus = due ? grams("0.05") : 0 as coins;
        val res = coll.sendRegisterSubdomain(
            user.address,
            i + 10,
            budgetLabel(length),
            true,
            content,
            { value: quote.requiredValue + surplus, bounce: true },
        );
        expect(res).toHaveSuccessfulTx({ to: coll.address });
        expect(coll.getIsMintPending(budgetLabel(length).hash())).toEqual(false);
        expect(coll.getMintedCount()).toEqual(count + i + 1);
        expect(
            testing.getAccountBalance(coll.address) + collectionRent(res, coll.address),
        ).toEqual(before + quote.effectivePrice);
        expect(res.findTransaction({ from: coll.address, to: parent.address }) != null).toEqual(
            heartbeat,
        );
        val refunded = mintExcesses(res, coll.address, user.address, i + 10);
        expect(refunded).toBeGreater(surplus + grams("0.02"));
        expect(refunded < surplus + MINT_FEE_BUFFER + ITEM_READY_VALUE).toEqual(true);
        i += 1;
    }
}

fun internalBudgetValue(tx: TlbTransaction): coins {
    val info = tx.loadInMsg<Excesses>().info;
    if (info is TlbInternalMessage) {
        return info.value.grams;
    }
    throw 0;
}

get fun `test mint budget: 75 names and 32 metadata cells`() {
    stressBudget(75, false, false);
}

get fun `test mint budget: 1000 names due renewal and overpayment`() {
    stressBudget(1000, false, true);
}

get fun `test mint budget: Linked registry never adds parent renewal`() {
    stressBudget(1000, true, true);
}

get fun `test mint budget: interleaved mints refund only their own execution funds`() {
    testing.setNow(1700000000);
    val (coll, _parent, _admin, user) = deployLockedCollection();
    val before = testing.getAccountBalance(coll.address);
    val labels: array<string> = ["alice", "bobby"];
    var deployments: array<cell> = [];
    var i = 0;
    repeat (2) {
        val label = labels.get(i);
        val quote = coll.getMintQuote(user.address, 5);
        val registered = testing.processSingleTraceStep(
            user.address,
            createMessage({
                bounce: true,
                dest: coll.address,
                value: quote.requiredValue + (i == 0 ? grams("0.2") : 0 as coins),
                body: RegisterSubdomain {
                    queryId: 100 + i,
                    label: labelSlice(label).toCell(),
                    setWalletToMinter: true,
                    content: testOnchainMetadata(),
                },
            }),
        );
        expect(registered.outMessages.size()).toEqual(2);
        deployments.push(registered.outMessages.atCell(0));
        val refund = registered.outMessages.at<Excesses>(1);
        expect(refund.info.dest).toEqual(user.address);
        expect(refund.loadBody().queryId).toEqual(100 + i);
        expect(testing.getAccountBalance(coll.address)).toEqual(before + grams("5") * (i + 1));
        expect(coll.getIsMintPending(labelIndex(label))).toEqual(true);
        expect(coll.getWithdrawableRevenue()).toEqual(0);
        i += 1;
    }
    i = 0;
    repeat (2) {
        val initialized = testing.processSingleTraceStep(
            coll.address,
            OutMessage { messageCell: deployments.get(i) },
        );
        val ready = initialized.outMessages.at<ItemReady>(0);
        val confirmed = net.send(
            coll.getNftAddressByIndex(labelIndex(labels.get(i))),
            OutMessage { messageCell: initialized.outMessages.atCell(0) },
        );
        val refund = confirmed.findTransaction<Excesses>({ from: coll.address, to: user.address });
        expect(refund).toBeNotNull();
        expect(refund!.loadBody<Excesses>().queryId).toEqual(ready.loadBody().queryId);
        expect(internalBudgetValue(refund!)).toBeGreater(0);
        expect(testing.getAccountBalance(coll.address)).toEqual(before + grams("10"));
        expect(coll.getWithdrawableRevenue()).toEqual(grams("5") * (i + 1));
        expect(coll.getIsMintPending(labelIndex(labels.get(i)))).toEqual(false);
        i += 1;
    }
    expect(coll.getMintedCount()).toEqual(2);
}

get fun `test mint budget: confirmation succeeds at doubled gas prices with NFT reserve intact`() {
    testing.setNow(1700000000);
    val (coll, _parent, user) = seededBudgetCollection(1000, false);
    val originalConfig = testing.getConfig();
    var config = originalConfig;
    var prices = config.getGasPrices(BASECHAIN);
    prices.flatGasPrice *= 2;
    prices.other.gasPrice *= 2;
    config.setGasPrices(prices, BASECHAIN);
    expect(testing.setConfig(config)).toEqual(true);
    val before = testing.getAccountBalance(coll.address);
    val label = budgetLabel(MAX_DOMAIN_SIZE);
    val quote = coll.getMintQuote(user.address, MAX_DOMAIN_SIZE);
    expect(quote.requiredValue - quote.effectivePrice).toEqual(grams("0.1"));
    val result = coll.sendRegisterSubdomain(
        user.address,
        507,
        label,
        true,
        maxCellsContent(),
        { value: quote.requiredValue, bounce: true },
    );
    expect(result).toHaveSuccessfulTx({ from: coll.address, deploy: true });
    val item = coll.getNftAddressByIndex(label.hash());
    val ready = result.findTransaction<ItemReady>({ from: item, to: coll.address });
    expect(ready).toBeNotNull();
    val readyInfo = ready!.loadInMsg<ItemReady>().info;
    if (readyInfo is TlbInternalMessage) {
        expect(readyInfo.value.grams).toEqual(ITEM_READY_VALUE);
    } else {
        throw 0;
    }
    expect(coll.getIsMintPending(label.hash())).toEqual(false);
    expect(coll.getMintedCount()).toEqual(1001);
    expect(coll.getWithdrawableRevenue()).toEqual(quote.effectivePrice);
    expect(testing.getAccountBalance(coll.address)).toEqual(before + quote.effectivePrice);
    expect(testing.getAccountBalance(item)).toBeGreaterOrEqual(MIN_TONS_FOR_STORAGE);
    expect(mintExcesses(result, coll.address, user.address, 507)).toBeGreater(0);
    expect(result.findTransaction<GetMintStatus>({ from: coll.address })).toEqual(null);
    expect(testing.setConfig(originalConfig)).toEqual(true);
}
