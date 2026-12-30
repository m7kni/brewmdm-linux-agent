# Changelog

## [0.1.8](https://github.com/m7kni/brewmdm-linux-agent/compare/v0.1.7...v0.1.8) (2026-12-30)


### Bug Fixes

* **ubuntu:** maintain updater history before new runs ([#372](https://github.com/m7kni/brewmdm-linux-agent/issues/372)) ([6b1e546](https://github.com/m7kni/brewmdm-linux-agent/commit/6b1e5460ff8ccdfa69ff58e5fdebd5db0ba9f737))

## [0.1.7](https://github.com/m7kni/brewmdm-linux-agent/compare/v0.1.6...v0.1.7) (2026-12-28)


### Features

* implement host-authorised Ubuntu 24.04 security updates ([#351](https://github.com/m7kni/brewmdm-linux-agent/issues/351)) ([8e3f98e](https://github.com/m7kni/brewmdm-linux-agent/commit/8e3f98eb590be9b6a34f0ab8b960a1e58f4326c7))


### Bug Fixes

* **updates:** reuse APT depcache across security plan checks ([#354](https://github.com/m7kni/brewmdm-linux-agent/issues/354)) ([1806efb](https://github.com/m7kni/brewmdm-linux-agent/commit/1806efb7610688ab129b02fc8dc34d651a0123e2))

## [0.1.6](https://github.com/m7kni/brewmdm-linux-agent/compare/v0.1.5...v0.1.6) (2026-12-28)


### Features

* report Ubuntu security updates with enrolled device facts ([#345](https://github.com/m7kni/brewmdm-linux-agent/issues/345)) ([1ea6fad](https://github.com/m7kni/brewmdm-linux-agent/commit/1ea6fad66d4f85a8a5246255a1a4e66da0fcdc52))


### Bug Fixes

* keep tagged runtime inputs on manual package retries ([#343](https://github.com/m7kni/brewmdm-linux-agent/issues/343)) ([82a4726](https://github.com/m7kni/brewmdm-linux-agent/commit/82a47262050a84bd0475f9c91dbb04ef82cc351e))

## [0.1.5](https://github.com/m7kni/brewmdm-linux-agent/compare/v0.1.4...v0.1.5) (2026-12-27)


### Features

* enforce signed Linux formula policy and read version locks ([#341](https://github.com/m7kni/brewmdm-linux-agent/issues/341)) ([12fbda2](https://github.com/m7kni/brewmdm-linux-agent/commit/12fbda2f5b7004a1836f3a34f783c52655dcbc94))

## [0.1.4](https://github.com/m7kni/brewmdm-linux-agent/compare/v0.1.3...v0.1.4) (2026-12-27)


### Bug Fixes

* **deps:** pin core 0.1.46 and protocol 4.2.1 ([#331](https://github.com/m7kni/brewmdm-linux-agent/issues/331)) ([01104fd](https://github.com/m7kni/brewmdm-linux-agent/commit/01104fda093297ea24a1a1f8b13cc459733fb471))
* **inventory:** scope catalogue details with read-only policy ([#330](https://github.com/m7kni/brewmdm-linux-agent/issues/330)) ([6ee6f03](https://github.com/m7kni/brewmdm-linux-agent/commit/6ee6f0319cb4b0f85a6afe769ff77fc98618e0a7))
* **packaging:** align snapshot versions with the binary ([#327](https://github.com/m7kni/brewmdm-linux-agent/issues/327)) ([3f37034](https://github.com/m7kni/brewmdm-linux-agent/commit/3f3703471a41595eb6d0e985385503cbeffcfa21))

## [0.1.3](https://github.com/m7kni/brewmdm-linux-agent/compare/v0.1.2...v0.1.3) (2026-12-25)


### Performance Improvements

* **observe:** measure and parallelise independent Linux Homebrew probes ([#310](https://github.com/m7kni/brewmdm-linux-agent/issues/310)) ([72b12ce](https://github.com/m7kni/brewmdm-linux-agent/commit/72b12ce2e39ebc013d7f7e54ff187af9c57d7f04))

## [0.1.2](https://github.com/m7kni/brewmdm-linux-agent/compare/v0.1.1...v0.1.2) (2026-12-24)


### Features

* **operations:** contain single-formula changes on Linux ([#279](https://github.com/m7kni/brewmdm-linux-agent/issues/279)) ([832252b](https://github.com/m7kni/brewmdm-linux-agent/commit/832252b7baa94093ff68179444997e33872f7466))
* **packaging:** show the installed release and reject future inventory metadata ([#290](https://github.com/m7kni/brewmdm-linux-agent/issues/290)) ([e2f1449](https://github.com/m7kni/brewmdm-linux-agent/commit/e2f14496dabbc9e6a73a8feaec7d528deced47b1))


### Bug Fixes

* collect fresh post-launch inventory after a backwards clock step ([#299](https://github.com/m7kni/brewmdm-linux-agent/issues/299)) ([aca99dc](https://github.com/m7kni/brewmdm-linux-agent/commit/aca99dc0053104545d8169692776cf3cf890e297))
* distinguish joined guest replies from firmware serial output ([#300](https://github.com/m7kni/brewmdm-linux-agent/issues/300)) ([8910b05](https://github.com/m7kni/brewmdm-linux-agent/commit/8910b05800629fd57a7a95de50029d25e1880f8c))
* **linux:** explain reporting failures, detect copied enrolments and check launch deadlines ([#295](https://github.com/m7kni/brewmdm-linux-agent/issues/295)) ([1fbbfc8](https://github.com/m7kni/brewmdm-linux-agent/commit/1fbbfc84cdc891e364ab743d2d59185783ed9d21))
* **linux:** measure formula leases with the suspend-aware boot clock ([#289](https://github.com/m7kni/brewmdm-linux-agent/issues/289)) ([b723709](https://github.com/m7kni/brewmdm-linux-agent/commit/b723709dfdefbfb3e155f53e17672a7bf40c17ae))
* **linux:** qualify bottle extraction and verify removal of all formula versions ([#282](https://github.com/m7kni/brewmdm-linux-agent/issues/282)) ([6d5f1c2](https://github.com/m7kni/brewmdm-linux-agent/commit/6d5f1c20244d16620a6d5d3cbf5e41538f2aca30))
* **linux:** surface agent failures and repair the joined lifecycle build ([#291](https://github.com/m7kni/brewmdm-linux-agent/issues/291)) ([eee45a5](https://github.com/m7kni/brewmdm-linux-agent/commit/eee45a5b5411ee034915f007dc17960984375869))
* **packaging:** isolate the link trace for each release executable ([#281](https://github.com/m7kni/brewmdm-linux-agent/issues/281)) ([7d4e8e4](https://github.com/m7kni/brewmdm-linux-agent/commit/7d4e8e4b3fae54f63fdd690495a89f89c8003ad5))
* **release:** publish only after verifying the tagged draft ([#288](https://github.com/m7kni/brewmdm-linux-agent/issues/288)) ([5ea2a72](https://github.com/m7kni/brewmdm-linux-agent/commit/5ea2a7260268757fe708225aeb07f4a2f12f063c))
* verify the linked formula version and the packaged extractor ([#297](https://github.com/m7kni/brewmdm-linux-agent/issues/297)) ([6b41238](https://github.com/m7kni/brewmdm-linux-agent/commit/6b41238495c4d9603d645dd9d5c8e7e73a6b104a))

## [0.1.1](https://github.com/m7kni/brewmdm-linux-agent/compare/v0.1.0...v0.1.1) (2026-12-24)


### Features

* **packaging:** publish verified Debian and RPM packages with licence notices ([#278](https://github.com/m7kni/brewmdm-linux-agent/issues/278)) ([53056b2](https://github.com/m7kni/brewmdm-linux-agent/commit/53056b28806fa786206e86ae74593ef640e93349))


### Bug Fixes

* **packages:** let the Homebrew owner check the executable on Fedora ([#276](https://github.com/m7kni/brewmdm-linux-agent/issues/276)) ([0354f72](https://github.com/m7kni/brewmdm-linux-agent/commit/0354f72473e16a5bccdccf427c2fc697b02f988f))

## 0.1.0 (2026-12-24)


### Features

* **cli:** list installed and outdated Linux formulae with bottle availability ([#270](https://github.com/m7kni/brewmdm-linux-agent/issues/270)) ([763d2a6](https://github.com/m7kni/brewmdm-linux-agent/commit/763d2a6d468e8bc22c4359a9c0dcb9c2260c13a3))
* **inventory:** report Linux bottle availability for verified policy terms ([#269](https://github.com/m7kni/brewmdm-linux-agent/issues/269)) ([7927e25](https://github.com/m7kni/brewmdm-linux-agent/commit/7927e2589d6e360d91fe33ba72d3178e7645fab1))
* **inventory:** report Linux hardware, boot and root encryption evidence ([#267](https://github.com/m7kni/brewmdm-linux-agent/issues/267)) ([7ea9b97](https://github.com/m7kni/brewmdm-linux-agent/commit/7ea9b97d3c50734e204111767e70e0dc2f6b6b26))
* **inventory:** report Linux memory and root filesystem space ([#260](https://github.com/m7kni/brewmdm-linux-agent/issues/260)) ([8ca6214](https://github.com/m7kni/brewmdm-linux-agent/commit/8ca62146a3fb6f59354bcea5a87ac3ceeef2a58c))
* **inventory:** report Linux security modules and kernel lockdown ([#261](https://github.com/m7kni/brewmdm-linux-agent/issues/261)) ([ae7debe](https://github.com/m7kni/brewmdm-linux-agent/commit/ae7debea36d61ebf209d58a6a4d946e1e98d1a4e))
* **policy:** journal Linux formula evidence across restarts ([#272](https://github.com/m7kni/brewmdm-linux-agent/issues/272)) ([5a2b765](https://github.com/m7kni/brewmdm-linux-agent/commit/5a2b7654aa692350d703e91bd8101ce2cf6cfac2))
* **policy:** persist the Linux policy floor and formula operation journal ([#271](https://github.com/m7kni/brewmdm-linux-agent/issues/271)) ([83d4cbe](https://github.com/m7kni/brewmdm-linux-agent/commit/83d4cbe857bd3e2f2de2b768217a7e64063e3a12))
* **policy:** preview signed Linux formula terms against local inventory ([#264](https://github.com/m7kni/brewmdm-linux-agent/issues/264)) ([ea0d3b0](https://github.com/m7kni/brewmdm-linux-agent/commit/ea0d3b03cfd099cec79f01523c3365607660d0f9))
* **protocol:** pin protocol 4.1.0 and agent core v0.1.38 ([#266](https://github.com/m7kni/brewmdm-linux-agent/issues/266)) ([61a71cf](https://github.com/m7kni/brewmdm-linux-agent/commit/61a71cf3d6ca193916313bbe51a63335dcd5c586))
* **updates:** assess Ubuntu security updates from local APT indexes ([#268](https://github.com/m7kni/brewmdm-linux-agent/issues/268)) ([d0321f9](https://github.com/m7kni/brewmdm-linux-agent/commit/d0321f9cdfb39909650993ed03453e489ae6a34c))


### Bug Fixes

* **observe:** handle third-party formulae and stale or empty Homebrew caches ([#274](https://github.com/m7kni/brewmdm-linux-agent/issues/274)) ([e6e1444](https://github.com/m7kni/brewmdm-linux-agent/commit/e6e1444b862fa5ddc62f0dfece1a8a91e276ae83))
* **packages:** make Linux enrolment work on Fedora 44 and Ubuntu 26.04 ([#273](https://github.com/m7kni/brewmdm-linux-agent/issues/273)) ([f647ff3](https://github.com/m7kni/brewmdm-linux-agent/commit/f647ff39995cfe923f06766aa27e2b03d4f65927))
