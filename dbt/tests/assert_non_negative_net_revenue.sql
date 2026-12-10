select
    order_id,
    net_order_revenue
from {{ ref('fct_orders') }}
where net_order_revenue < 0

{% if var('simulate_dq_failure', false) %}
union all
select
    'SIMULATED-DQ-FAILURE' as order_id,
    cast(-1 as numeric) as net_order_revenue
{% endif %}
