#!/bin/sh

set -e

uname -a
echo "/proc/sys/kernel/core_pattern: "`cat /proc/sys/kernel/core_pattern`
ulimit -c
getent --version | head -n 1
if ! getent ahosts ::
then
  echo "WARNING: IPv6 is broken!" >&2
fi

. $(dirname $0)/functions

if [ -n "`which ${CC}`" ]
then
  ${CC} --version
fi

PYTHON_CMD="${PYTHON_CMD:-"python"}"

sleep_until() {
  ${PYTHON_CMD} -c "from time import time, sleep; tleft=${TEST_EPOCH} + ${1} - time(); sleep(tleft) if tleft > 0 else False;"
}

rtpproxy_get_stats() {
  local RQC_CMD="${RQC} -b -s ${RTPP_SOCK_STATS}"
  if [ x"${RTPP_PRE_STAT_TIMEOUT}" != x"" ]
  then
    sleep_until ${RTPP_PRE_STAT_TIMEOUT}
    ${RQC_CMD} -i "${BUILDDIR}/rtpproxy.stats.input" > rtpproxy.stats
  else
    truncate -s 0 rtpproxy.stats
  fi
  sleep_until ${RTPP_STAT_TIMEOUT}
  ${RQC_CMD} -i "${BUILDDIR}/rtpproxy.stats.input" >> rtpproxy.stats
}

pp_file() {
  file="${1}"
  fname="`basename ${file}`"
  shift
  ${PP_CMD} -Iscenarios/ "${@}" "${file}" -o "${fname%.in}.pp"
  grep -v '^#' "${fname%.in}.pp" | cat -s > "${fname%.in}${PP_SUF}"
}

start_mm() {
  if [ -e "${MM_PIDF}" ]
  then
    rm "${MM_PIDF}"
  fi
  MM_CFG=""
  case "${MM_TYPE}" in
  go-b2bua)
    MM_LOG="${BUILDDIR}/b2bua.log"
    test -e ${MM_LOG} && rm ${MM_LOG}
    ${MM_ROOT}/b2bua_radius -L ${MM_LOG} \
        -static_route="localhost:5062;ash=SIP-Hello1%3A%20World%21;ash=SIP-Hello2%3A%20World%21" \
        -rtp_proxy_clients="${RTPP_SOCK_TEST}" -b2bua_socket="${MM_SOCK}" -rtpp_hrtb_ival=120 \
        --allowed_pts="18,0,2,4,8,96,98,98,101" \
        -rtpp_hrtb_retr_ival=120 -u -acct_enable=0 -f >${MM_LOG} 2>&1 &
    MM_PID=${!}
    ;;
  b2bua)
    MM_LOG="${BUILDDIR}/b2bua.log"
    if [ -e ${MM_LOG} ]
    then
      rm ${MM_LOG}
    fi
    if [ "${RTPPC_TYPE}" = "rtp.io" ]
    then
      ST_PARAMS="`echo "${RTPP_PORTS} ${RTPP_TO_PARAMS} ${RTPP_LISTEN}" | \
        sed 's/  / /g ; s/ /;/g'`"
      RTPP_SOCK_TEST="${RTPP_SOCK_TEST}${ST_PARAMS}"
      RTPP_SOCK_PARAM="--rtp_proxy_client"
    else
      RTPP_SOCK_PARAM="--rtp_proxy_clients"
    fi
    sed "s|%%SIPPY_ROOT%%|${MM_ROOT}|g" ${BUILDDIR}/install_depends/b2bua_test.py.in > \
      ${MM_ROOT}/sippy/b2bua_test.py
    chmod 755 ${MM_ROOT}/sippy/b2bua_test.py
    if [ -e "${MM_SOCK_BARE}" ]
    then
      rm "${MM_SOCK_BARE}"
    fi
    B2BUA_AUTH_OPT="--auth_enable=off"
    B2BUA_SCENARIO_OPT=""
    if [ -n "${MM_AUTH}" -a -f "scenarios/${MM_AUTH}/setup.sh" ]
    then
      # Scenario-provisioned MM (e.g. the SIP25519 local-realm B2BUA):
      # setup.sh writes b2bua.cfg (and any key material) into the
      # BUILDDIR.  The MM is started with its authentication enabled
      # and the scenario config, and the voiptests UAC/UAS processes
      # use the MM's sippy tree so the scenario's UA-side features come
      # from the MM branch.
      #
      # Remove stale scenario-owned artifacts from any prior run (files
      # only; no PIDs are signaled) and keep the cleanup scoped: the
      # same files are removed again on exit of this harness run.
      rm -f "b2bua.cfg" "b2bua.sock"
      rm -rf "sip25519_keys"
      trap 'rm -f "b2bua.cfg" "b2bua.sock"; rm -rf "sip25519_keys"' EXIT
      # Pass MM_ROOT (and the interpreter) explicitly to the child
      # setup script: CI invokes this harness without an inherited
      # MM_ROOT (functions derives it from BUILDDIR).
      MM_ROOT="${MM_ROOT}" PYTHON_CMD="${PYTHON_CMD}" \
        sh -x "scenarios/${MM_AUTH}/setup.sh"
      B2BUA_AUTH_OPT=""
      B2BUA_SCENARIO_OPT="-Cb2bua.cfg"
      # Alice/Bob (and the other scenario test processes) must resolve
      # sippy from the MM tree: prepend MM_ROOT to PYTHONPATH for the
      # children (b2bua itself pins its own sys.path in b2bua_test.py).
      export PYTHONPATH="${MM_ROOT}${PYTHONPATH:+:${PYTHONPATH}}"
    fi
    SIPLOG_LOGFILE_FILE="${MM_LOG}" SIPLOG_BEND="file" \
     ${PYTHON_CMD} ${MM_ROOT}/sippy/b2bua_test.py --sip_address='*' \
     --sip_port=5060 --foreground=on --acct_enable=off ${B2BUA_AUTH_OPT} \
     --static_route="localhost:5062;ash=SIP-Hello1%3A%20World%21;ash=SIP-Hello2%3A%20World%21" \
     --b2bua_socket="${MM_SOCK}" ${RTPP_SOCK_PARAM}="${RTPP_SOCK_TEST}" \
     --allowed_pts="18,0,2,4,8,[G726-40/8000],[G726-24/8000],[G726-16/8000],[telephone-event/8000]" \
     ${B2BUA_SCENARIO_OPT} --logfile="${MM_LOG}" &
    MM_PID=${!}
    i=0
    MM_WAITREADY=$((${MM_WAITREADY:-"4"}))
    while [ ! -e "${MM_SOCK_BARE}" ]
    do
      if [ ${i} -gt ${MM_WAITREADY} ]
      then
        report_rc_log 1 "${MM_LOG}" "Waiting for the B2BUA to become ready"
      fi
      sleep 1
      i=$((${i} + 1))
    done
    ${RQC} -b -s "${MM_SOCK}" L || \
     report_rc_log ${?} "${MM_LOG}" "Checking if ${MM_SOCK} works"
    ;;

  opensips)
    MM_CFG="opensips.cfg"
    MM_BIN="${MM_ROOT}/opensips"
    RTPP_PARAMS="${RTPP_PORTS} ${RTPP_TO_PARAMS} ${RTPP_LISTEN}"
    pp_file "scenarios/${MM_AUTH}/${MM_CFG}.in" -DRTPP_SOCK_TEST=\"${RTPP_SOCK_TEST}\" -DOPENSIPS_VER=${MM_VER} \
     -DOPENSIPS_VER_FULL=${MM_VER_FULL} -DMM_AUTH="${MM_AUTH}" -DMM_ROOT="${MM_ROOT}" \
     -DRTPPC_TYPE="${RTPPC_TYPE}" -DRTPP_PARAMS="${RTPP_PARAMS}" \
     -DRTPP_NOTIFY_SOCK=\"${RTPP_NOTIFY_SOCK_SPEC}\" -DRTPP_NOTIFY_ARG="${RTPP_NOTIFY_ARG}"
    for nret in 0 1 2
    do
      PP_SUF=".nr${nret}" pp_file scenarios/${MM_AUTH}/rtpproxy.opensips.output.in -DOPENSIPS_VER=${MM_VER} \
       -DOPENSIPS_VER_FULL=${MM_VER_FULL} -DNRET=${nret}
    done
    set +e
    ${MM_BIN} -f "${MM_CFG}" -C
    MM_DRUN_RC="${?}"
    if [ ${MM_DRUN_RC} -gt 127 ]
    then
      apt install -y gdb
      gdb --batch -ex "run" -ex "bt" --args ${MM_BIN} -f "${MM_CFG}" -C
    fi
    report_rc_log "${MM_DRUN_RC}" "${MM_CFG}" "Checking ${MM_TYPE} config"
    set -e
    echo "--- Config Begins ---"
    cat -n "${MM_CFG}"
    echo "--- Config Ends ---"
    _MM_ARGS="-f ${MM_CFG} ${MM_ARGS} -F -n 1"
    if [ "${MM_BRANCH}" != "master" -a "${MM_VER}" -lt 30 ]
    then
      _MM_ARGS="${_MM_ARGS} -E"
    fi
    ${MM_BIN} ${_MM_ARGS} &
    MM_PID=${!}
    ;;

  kamailio)
    MM_CFG="kamailio.cfg"
    if [ "${MM_BRANCH}" != "master" -a ${MM_VER_FULL} -lt 50 ]
    then
      KROOT="${MM_ROOT}"
    else
      KROOT="${MM_ROOT}/src"
      KOPTS="-Y /tmp"
    fi
    if [ -x "${MM_ROOT}/build/src/kamailio" ]; then
      KROOT="${MM_ROOT}/build/src"
    fi
    KBIN="${KROOT}/kamailio"
    KAM_MPATH="${KROOT}/modules/"
    pp_file "scenarios/${MM_AUTH}/${MM_CFG}.in" -DRTPP_SOCK_TEST=\"${RTPP_SOCK_TEST}\" -DKAMAILIO_VER=${MM_VER} \
     -DKAMAILIO_VER_FULL=${MM_VER_FULL} -DKAM_MPATH=\"${KAM_MPATH}\"
    for nret in 0 1 2
    do
      PP_SUF=".nr${nret}" pp_file scenarios/${MM_AUTH}/rtpproxy.kamailio.output.in -DKAMAILIO_VER=${MM_VER} \
       -DKAMAILIO_VER_FULL=${MM_VER_FULL} -DNRET=${nret}
    done
    #sed "s|%%RTPP_SOCK_TEST%%|${RTPP_SOCK_TEST}|" < kamailio.cfg.in > kamailio.cfg
    set +e
    "${KBIN}" ${KOPTS} -f "${MM_CFG}" -c
    MM_DRUN_RC="${?}"
    report_rc_log "${MM_DRUN_RC}" "${MM_CFG}" "Checking ${MM_TYPE} config"
    set -e
    "${KBIN}" ${KOPTS} -f "${MM_CFG}" -DD -E -n 1 &
    MM_PID=${!}
    ;;

  siphon)
    MM_CFG="siphon.yaml"
    MM_LOG="${BUILDDIR}/siphon.log"
    MM_BIN="${MM_ROOT}/target/release/siphon"
    case "${RTPPC_TYPE}" in
    udp)
      SIPHON_RTPP_ADDRESS="127.0.0.1:22222"
      ;;
    udp6)
      SIPHON_RTPP_ADDRESS="[::1]:22222"
      ;;
    *)
      echo "RTPPC_TYPE=${RTPPC_TYPE} is not supported by ${MM_TYPE}" 1>&2
      return 1
      ;;
    esac
    sed "s|%%RTPP_ADDRESS%%|${SIPHON_RTPP_ADDRESS}|g ; \
     s|%%SCRIPT_PATH%%|${BUILDDIR}/scenarios/${MM_AUTH}/siphon_script.py|g" \
     "scenarios/${MM_AUTH}/${MM_CFG}.in" > "${MM_CFG}"
    for nret in 0 1 2
    do
      PP_SUF=".nr${nret}" pp_file scenarios/${MM_AUTH}/rtpproxy.siphon.output.in -DNRET=${nret}
    done
    ${MM_BIN} -c "${MM_CFG}" >${MM_LOG} 2>&1 &
    MM_PID=${!}
    ;;

  *)
    echo "Unknown MM_TYPE: ${MM_TYPE}" 1>&2
    return 1
  esac

  ALICE_ARGS="${ALICE_ARGS:-"-46"}"
  echo ${MM_PID} > "${MM_PIDF}"
  sleep_until ${MM_INIT_DELAY}
  return 0
}

cleanup_rtpp_socks() {
  for sock in "${RTPP_SOCK_BARE}" in "${RTPP_SOCK_STATS}"
  do
    if [ -e "${sock}" ]
    then
      rm "${sock}"
    fi
  done
}

#"${BUILDDIR}/install_depends/opensips.sh"

RTPP_PIDF="${BUILDDIR}/rtpproxy.pid"
MM_PIDF="${BUILDDIR}/sstua.pid"
ALICE_PIDF="${BUILDDIR}/alice.pid"
BOB_PIDF="${BUILDDIR}/bob.pid"

cd ${BUILDDIR}

for pidf in "${RTPP_PIDF}" "${MM_PIDF}" "${ALICE_PIDF}" "${BOB_PIDF}"
do
  if [ ! -e "${pidf}" ]
  then
    continue
  fi
  pid=`cat ${pidf}`
  kill -TERM "${pid}" || true
done

RTPP_NOTIFY_ARG=""
if [ "${MM_TYPE}" = "opensips" ]
then
  RTPP_NOTIFY_SOCK="${RTPP_NOTIFY_SOCK:-"${BASEDIR}/rtpproxy_timeout.sock"}"
  RTPP_NOTIFY_SOCK_SPEC="unix:${RTPP_NOTIFY_SOCK}"
  RTPP_NOTIFY_ARG="-n ${RTPP_NOTIFY_SOCK_SPEC} ${RTPP_TO_PARAMS}"
  if [ -e "${RTPP_NOTIFY_SOCK}" ]
  then
    rm "${RTPP_NOTIFY_SOCK}"
  fi
elif [ x"${MM_SOCK}" != x"" ]
then
  RTPP_NOTIFY_ARG="-n ${MM_SOCK} ${RTPP_TO_PARAMS}"
fi

cleanup_rtpp_socks

GMTM="${RTPPROXY_DIST}/python/tools/getmonotime.py"

MR_TIME="`${PYTHON_CMD} ${GMTM} -r`"
SIPLOG_TSTART="`echo ${MR_TIME} | awk '{print $2}'`"
export SIPLOG_TSTART
TEST_EPOCH="${SIPLOG_TSTART}"
SIPLOG_TFORM="rel"
export SIPLOG_TFORM
RTPP_LOG_TSTART="`echo ${MR_TIME} | awk '{print $1}'`"
export RTPP_LOG_TSTART
RTPP_LOG_TFORM="rel"
export RTPP_LOG_TFORM

RTPP_LISTEN="-s ${RTPP_SOCK_STATS} -l 0.0.0.0"
if [ "${ALICE_ARGS}" != "-4" ]
then
  RTPP_LISTEN="${RTPP_LISTEN} -6 /::"
fi

if [ "${RTPPC_TYPE}" != "rtp.io" ]
then
  RTPP_ARGS="-p ${RTPP_PIDF} -d dbug -F -f -s ${RTPP_SOCK_UDP} \
    -s ${RTPP_SOCK_CUNIX} -s ${RTPP_SOCK_UNIX} -s ${RTPP_SOCK_TCP} \
    ${RTPP_PORTS} ${RTPP_LISTEN} ${RTPP_NOTIFY_ARG}"
  if [ "${RTPPC_TYPE}" = "udp6" ]
  then
    RTPP_ARGS="${RTPP_ARGS} -s ${RTPP_SOCK_UDP6}"
  fi
  if [ "${RTPPC_TYPE}" = "tcp6" ]
  then
    RTPP_ARGS="${RTPP_ARGS} -s ${RTPP_SOCK_TCP6}"
  fi
  ${RTPPROXY} ${RTPP_ARGS} > rtpproxy.rout 2>rtpproxy.log &
  RTPP_PID=${!}
  sleep 1
  i=0
  while [ ! -e "${RTPP_SOCK_BARE}" ]
  do
    if [ ${i} -gt 4 ]
    then
      report_rc_log 1 "rtpproxy.rout rtpproxy.log" "Waiting for the RTPproxy to become ready"
    fi
    sleep 1
    i=$((${i} + 1))
  done
  sleep 1
  ${RQC} -b -s "${RTPP_SOCK_TEST}" I || \
    report_rc_log ${?} "rtpproxy.rout rtpproxy.log" "Checking if ${RTPP_SOCK_TEST} works"
fi

BOB_ARGS="-P 5062 -T $((${BOB_TIMEOUT} + ${MM_INIT_DELAY}))"
if [ -n "${TEST_SET_MIGHTFAIL}" ]
then
  BOB_ARGS="${BOB_ARGS} -m ${TEST_SET_MIGHTFAIL}"
  ALICE_ARGS="${ALICE_ARGS} -m ${TEST_SET_MIGHTFAIL}"
fi
MM_AUTH="${MM_AUTH}" ${PYTHON_CMD} bob.py -l '*' ${BOB_ARGS} 2>bob.log &
BOB_PID=${!}
echo "${BOB_PID}" > "${BOB_PIDF}"
start_mm

if [ "${RTPPC_TYPE}" = "rtp.io" ]
then
  ${RQC} -b -s "${RTPP_SOCK_STATS}" I || \
    report_rc ${?} "Checking if ${RTPP_SOCK_STATS} works"
fi

MR_TIME="`${PYTHON_CMD} ${GMTM} -r`"
TEST_EPOCH="`echo ${MR_TIME} | awk '{print $2}'`"
rtpproxy_get_stats&
STATS_PID=${!}
MM_AUTH="${MM_AUTH}" ${PYTHON_CMD} alice.py -l '*' ${ALICE_ARGS} -t "${TEST_SET}" -P 5061 \
 -T ${ALICE_TIMEOUT} 2>alice.log &
ALICE_PID=${!}
echo "${ALICE_PID}" > "${ALICE_PIDF}"

set +e

wait ${STATS_PID}
STATS_RC="${?}"
wait ${ALICE_PID}
ALICE_RC="${?}"
wait ${BOB_PID}
BOB_RC="${?}"
if ! kill -TERM ${MM_PID}
then
  for corefile in `${SUDO} find /tmp/ -type f -name core\*`
  do
    gdb -batch --command=${BUILDDIR}/gdb.gettrace ${MM_BIN} ${corefile} >&2
  done
fi
echo "MM_PID: ${MM_PID}"
wait ${MM_PID}
MM_RC="${?}"
if [ ${ALICE_RC} -eq 0 -a ${BOB_RC} -eq 0 -a ${MM_RC} -eq 0 ]
then
  # Always give the RTPproxy enough time to execute final stats command,
  # before we SIGHUP it
  sleep_until $((${RTPP_STAT_TIMEOUT} + 6))
fi
if [ "${RTPPC_TYPE}" != "rtp.io" ]
then
  kill -HUP ${RTPP_PID}
  echo "RTPP_PID: ${RTPP_PID}"
  wait ${RTPP_PID}
  RTPP_RC="${?}"
else
  RTPP_RC=0
fi

rm -f "${ALICE_PIDF}" "${BOB_PIDF}"

if [ "${RTPPC_TYPE}" != "rtp.io" ]
then
  mv rtpproxy.rout rtpproxy._rout
  cat rtpproxy.stats rtpproxy._rout > rtpproxy.rout
  rm rtpproxy._rout
else
  cp rtpproxy.stats rtpproxy.rout
fi

cleanup_rtpp_socks

RRO_DIFF="rtpproxy.rout.diff.txt"
if [ "${MM_TYPE}" != "opensips" -a "${MM_TYPE}" != "kamailio" -a "${MM_TYPE}" != "siphon" ]
then
  RTPP_OUT="rtpproxy.${MM_TYPE}.output"
  # A scenario may run a restricted test set (e.g. the SIP25519 scenario
  # runs only the basic call) and provide its own expected RTP proxy
  # stats.
  SCENARIO_RTPP_OUT=""
  if [ -f "scenarios/${MM_AUTH}/rtpproxy.${MM_TYPE}.output" ]
  then
    SCENARIO_RTPP_OUT="scenarios/${MM_AUTH}/rtpproxy.${MM_TYPE}.output"
    RTPP_OUT="${SCENARIO_RTPP_OUT}"
  elif [ -f "scenarios/$(dirname "${MM_AUTH}")/rtpproxy.${MM_TYPE}.output" ]
  then
    # A scheme-parameterized scenario family (e.g.
    # b2bua/sip25519/<scheme>) shares one expected-stats file in the
    # family directory: the restricted test set is scheme-independent.
    SCENARIO_RTPP_OUT="scenarios/$(dirname "${MM_AUTH}")/rtpproxy.${MM_TYPE}.output"
    RTPP_OUT="${SCENARIO_RTPP_OUT}"
  fi
  if [ "${RTPP_VERSION}" != "debug" -o "${RTPPC_TYPE}" = "rtp.io" ]
  then
    grep -v "^MEMDEB" "${RTPP_OUT}" > "${RTPP_OUT}.pp"
    RTPP_OUT="${RTPP_OUT}.pp"
  fi
  diff -uB "${RTPP_OUT}" rtpproxy.rout > ${RRO_DIFF}
  RTPP_CHECK_RC="${?}"
else
  for nret in 0 1 2
  do
    RTPP_OUT="rtpproxy.${MM_TYPE}.output.nr${nret}"
    if [ "${RTPP_VERSION}" != "debug" -o "${RTPPC_TYPE}" = "rtp.io" ]
    then
      grep -v "^MEMDEB" "${RTPP_OUT}" > "${RTPP_OUT}.pp"
      RTPP_OUT="${RTPP_OUT}.pp"
    fi
    diff -uB "${RTPP_OUT}" rtpproxy.rout > ${RRO_DIFF}.${nret}
    RTPP_CHECK_RC="${?}"
    if [ ${RTPP_CHECK_RC} -eq 0 ]
    then
      break
    fi
  done
  mv ${RRO_DIFF}.0 ${RRO_DIFF}
fi

# A scenario-provided golden lives inside the repo tree: remove the
# derived (production-filtered) .pp next to it so no build artifact
# is left behind.
if [ -n "${SCENARIO_RTPP_OUT:-}" ]
then
  rm -f "${SCENARIO_RTPP_OUT}.pp"
fi
test ${RTPP_CHECK_RC} -eq 0 || cat ${RRO_DIFF}

report_rc_log "${ALICE_RC}" "${MM_CFG} alice.log bob.log rtpproxy.log ${MM_LOG}" "Checking if Alice is happy"
report_rc_log "${BOB_RC}" "${MM_CFG} bob.log alice.log rtpproxy.log ${MM_LOG}" "Checking if Bob is happy"

if [ "${RTPPC_TYPE}" != "rtp.io" ]
then
  report_rc_log "${RTPP_RC}" "${MM_CFG} rtpproxy.log ${MM_LOG} alice.log bob.log" "Checking RTPproxy exit code"
fi
if [ x"${MM_LOG}" != x"" ]
then
  report_rc_log "${RTPP_CHECK_RC}" "rtpproxy.log ${MM_LOG} ${RRO_DIFF} alice.log bob.log" "Checking RTPproxy stdout"
else
  report_rc_log "${RTPP_CHECK_RC}" "rtpproxy.log ${RRO_DIFF} alice.log bob.log" "Checking RTPproxy stdout"
fi
rm ${RRO_DIFF}

if [ x"${MM_LOG}" != x"" ]
then
  report_rc_log "${MM_RC}" "${MM_LOG}" "Checking ${MM_TYPE} exit code"
else
  report_rc "${MM_RC}" "Checking ${MM_TYPE} exit code"
fi
