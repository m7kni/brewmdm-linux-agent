# Changelog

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
